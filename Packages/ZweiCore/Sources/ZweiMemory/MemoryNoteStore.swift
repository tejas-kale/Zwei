import Foundation
import Synchronization
import ZweiDomain
import ZweiSource

/// Errors thrown by ``MemoryNoteStore``.
public enum MemoryStoreError: Error, Sendable, Equatable, LocalizedError {
    /// Core's body exceeded the 2,000-character limit.
    case coreExceedsLimit(count: Int, limit: Int)
    /// Core cannot be deleted (only edited or emptied).
    case cannotDeleteCore
    /// Conflict retries were exhausted while saving a note.
    case conflictRetryExhausted(noteID: String)
    /// Cloud record could not be decoded into a Topic note.
    case invalidRecord(noteID: String)
    /// The note changed on the server (e.g. a concurrent hand edit) since the caller read it.
    case serverRecordChanged(latest: TopicNote)
    /// Line index was out of range for a hand edit.
    case invalidLineIndex(Int)
    /// Hand edit text was empty.
    case emptyLineEdit

    public var errorDescription: String? {
        switch self {
        case .coreExceedsLimit(let count, let limit):
            "Core is \(count) characters, which exceeds the \(limit)-character limit."
        case .cannotDeleteCore:
            "Core cannot be deleted."
        case .conflictRetryExhausted(let noteID):
            "Could not resolve CloudKit conflicts while saving note '\(noteID)'."
        case .invalidRecord(let noteID):
            "Could not decode Topic note record '\(noteID)'."
        case .serverRecordChanged(let latest):
            "Note '\(latest.title)' was updated concurrently."
        case .invalidLineIndex(let index):
            "Line \(index) does not exist in this note."
        case .emptyLineEdit:
            "Line text cannot be empty."
        }
    }
}

/// Persistent store for Topic notes and Core backed by one encrypted CloudKit record per note.
///
/// Saves use `.ifServerRecordUnchanged` and merge on `serverRecordChanged` conflicts so hand edits and concurrent
/// updates are never silently lost. Keeps an in-memory snapshot (and optional local cache in ``SourceStore``) so
/// synchronous ``NoteStore`` reads stay fast.
public final class MemoryNoteStore: NoteStore, Sendable {
    private static let cacheKey = "memory.notes.cache"
    private static let maxConflictRetries = 5

    private struct Entry: Sendable {
        var note: TopicNote
        var changeTag: String?
        var systemFields: Data?
    }

    private let cloud: any MemoryCloudDatabase
    private let source: SourceStore?
    private let state: Mutex<[String: Entry]>

    public init(cloud: any MemoryCloudDatabase, source: SourceStore? = nil) {
        self.cloud = cloud
        self.source = source
        var initial: [String: Entry] = [:]
        if let data = try? source?.localValue(for: Self.cacheKey),
            let cached = try? JSONDecoder().decode([TopicNote].self, from: data)
        {
            for note in cached {
                initial[note.id] = Entry(note: note, changeTag: nil, systemFields: nil)
            }
        }
        self.state = Mutex(initial)
    }

    // MARK: NoteStore (synchronous reads from snapshot)

    public func core() throws -> TopicNote? {
        state.withLock { $0.values.first(where: { $0.note.isCore })?.note }
    }

    public func topicNotes() throws -> [TopicNote] {
        state.withLock { $0.values.map(\.note).filter { !$0.isCore } }
    }

    public func note(named name: String) throws -> TopicNote? {
        let query = InMemoryNoteStore.normalise(name)
        guard !query.isEmpty else { return nil }
        return state.withLock { entries in
            entries.values.first {
                InMemoryNoteStore.normalise($0.note.id) == query
                    || InMemoryNoteStore.normalise($0.note.title) == query
            }?.note
        }
    }

    // MARK: CloudKit sync & conflict-merging writes

    /// Returns the current known CloudKit changeTag for `id`, if loaded.
    public func changeTag(for id: String) -> String? {
        state.withLock { $0[id]?.changeTag }
    }

    /// Returns a snapshot of every loaded note's CloudKit changeTag, keyed by note id.
    public func allChangeTags() -> [String: String?] {
        state.withLock { entries in
            var map: [String: String?] = [:]
            for (id, entry) in entries {
                map[id] = entry.changeTag
            }
            return map
        }
    }

    /// Refreshes a single note from CloudKit into the local snapshot.
    @discardableResult
    public func refreshNote(id: String) async throws -> TopicNote? {
        guard let record = try await cloud.fetch(recordType: MemoryCloudSchema.noteRecordType, id: id),
            let note = try Self.decode(record)
        else {
            return state.withLock { $0[id]?.note }
        }
        state.withLock {
            $0[note.id] = Entry(note: note, changeTag: record.changeTag, systemFields: record.systemFields)
        }
        persistCache()
        return note
    }

    /// Saves a Topic note or Core with strict `.ifServerRecordUnchanged` semantics against `expectedChangeTag`.
    ///
    /// Unlike ``save(_:merge:)``, this does NOT silently merge conflicts: if either the local snapshot (e.g. a
    /// same-device hand edit) or the server (e.g. a cross-device hand edit) has a different `changeTag`, the snapshot
    /// is refreshed to the newer version and ``MemoryStoreError/serverRecordChanged(latest:)`` is thrown so the
    /// Writer can re-read and revise on top.
    @discardableResult
    public func saveStrict(_ note: TopicNote, expectedChangeTag: String?) async throws -> TopicNote {
        if note.isCore, note.body.count > TopicNote.coreCharacterLimit {
            throw MemoryStoreError.coreExceedsLimit(count: note.body.count, limit: TopicNote.coreCharacterLimit)
        }

        let currentEntry = state.withLock { $0[note.id] }
        if let currentEntry, currentEntry.changeTag != expectedChangeTag {
            // Another writer (such as a same-device hand edit) already updated this note since the caller read it.
            let latest = (try? await refreshNote(id: note.id)) ?? currentEntry.note
            throw MemoryStoreError.serverRecordChanged(latest: latest)
        }

        let record = try Self.encode(
            note,
            changeTag: expectedChangeTag,
            systemFields: currentEntry?.changeTag == expectedChangeTag ? currentEntry?.systemFields : nil
        )
        do {
            let savedRecord = try await cloud.saveIfUnchanged(record)
            state.withLock {
                $0[note.id] = Entry(
                    note: note, changeTag: savedRecord.changeTag, systemFields: savedRecord.systemFields)
            }
            persistCache()
            return note
        } catch MemoryCloudError.serverRecordChanged(let serverRecord) {
            guard let serverNote = try Self.decode(serverRecord) else {
                throw MemoryStoreError.invalidRecord(noteID: note.id)
            }
            state.withLock {
                $0[serverNote.id] = Entry(
                    note: serverNote, changeTag: serverRecord.changeTag, systemFields: serverRecord.systemFields)
            }
            persistCache()
            throw MemoryStoreError.serverRecordChanged(latest: serverNote)
        }
    }

    /// Fetches all Topic notes and Core from CloudKit and refreshes the local snapshot.
    @discardableResult
    public func refresh() async throws -> [TopicNote] {
        let records = try await cloud.fetchAll(recordType: MemoryCloudSchema.noteRecordType)
        var loaded: [String: Entry] = [:]
        for record in records {
            if let note = try Self.decode(record) {
                loaded[note.id] = Entry(note: note, changeTag: record.changeTag, systemFields: record.systemFields)
            }
        }
        state.withLock { $0 = loaded }
        persistCache()
        return loaded.values.map(\.note)
    }

    /// Saves a Topic note or Core as one encrypted CloudKit record using `.ifServerRecordUnchanged`.
    ///
    /// On `serverRecordChanged`, decodes the server's version, merges via `merge(server, incoming)`, and retries.
    /// Enforces the 2,000-character limit on Core.
    @discardableResult
    public func save(
        _ note: TopicNote,
        merge: @Sendable (TopicNote, TopicNote) -> TopicNote = TopicNote.mergeConflict
    ) async throws -> TopicNote {
        if note.isCore, note.body.count > TopicNote.coreCharacterLimit {
            throw MemoryStoreError.coreExceedsLimit(count: note.body.count, limit: TopicNote.coreCharacterLimit)
        }

        var candidate = note
        var currentEntry = state.withLock { $0[note.id] }
        if currentEntry == nil, let existingRecord = try await cloud.fetch(recordType: MemoryCloudSchema.noteRecordType, id: note.id),
            let serverNote = try Self.decode(existingRecord)
        {
            candidate = merge(serverNote, candidate)
            currentEntry = Entry(
                note: serverNote, changeTag: existingRecord.changeTag, systemFields: existingRecord.systemFields)
        }

        for _ in 0..<Self.maxConflictRetries {
            if candidate.isCore, candidate.body.count > TopicNote.coreCharacterLimit {
                throw MemoryStoreError.coreExceedsLimit(
                    count: candidate.body.count, limit: TopicNote.coreCharacterLimit)
            }
            let record = try Self.encode(
                candidate,
                changeTag: currentEntry?.changeTag,
                systemFields: currentEntry?.systemFields
            )
            do {
                let savedRecord = try await cloud.saveIfUnchanged(record)
                state.withLock {
                    $0[candidate.id] = Entry(
                        note: candidate, changeTag: savedRecord.changeTag, systemFields: savedRecord.systemFields)
                }
                persistCache()
                return candidate
            } catch MemoryCloudError.serverRecordChanged(let serverRecord) {
                guard let serverNote = try Self.decode(serverRecord) else {
                    throw MemoryStoreError.invalidRecord(noteID: candidate.id)
                }
                candidate = merge(serverNote, candidate)
                currentEntry = Entry(
                    note: serverNote, changeTag: serverRecord.changeTag, systemFields: serverRecord.systemFields)
            }
        }
        throw MemoryStoreError.conflictRetryExhausted(noteID: note.id)
    }

    /// Deletes a Topic note (refuses to delete Core).
    public func delete(id: String) async throws {
        if id == TopicNote.coreID || state.withLock({ $0[id]?.note.isCore == true }) {
            throw MemoryStoreError.cannotDeleteCore
        }
        try await cloud.delete(recordType: MemoryCloudSchema.noteRecordType, id: id)
        state.withLock { _ = $0.removeValue(forKey: id) }
        persistCache()
    }

    // MARK: Encoding (encrypted fields for content, plain fields for metadata only)

    public static func encode(
        _ note: TopicNote,
        changeTag: String? = nil,
        systemFields: Data? = nil
    ) throws -> MemoryCloudRecord {
        let payload = try JSONEncoder().encode(note)
        return MemoryCloudRecord(
            recordType: MemoryCloudSchema.noteRecordType,
            id: note.id,
            changeTag: changeTag,
            systemFields: systemFields,
            plain: [
                "updatedAt": .date(note.updatedAt),
                "isCore": .int(note.isCore ? 1 : 0),
            ],
            encrypted: [
                "title": .string(note.title),
                "body": .string(note.body),
                "payload": .data(payload),
            ]
        )
    }

    public static func decode(_ record: MemoryCloudRecord) throws -> TopicNote? {
        guard record.recordType == MemoryCloudSchema.noteRecordType else { return nil }
        if let data = record.encrypted["payload"]?.data {
            return try JSONDecoder().decode(TopicNote.self, from: data)
        }
        guard let title = record.encrypted["title"]?.string,
            let body = record.encrypted["body"]?.string
        else { return nil }
        let updatedAt = record.plain["updatedAt"]?.date ?? Date(timeIntervalSince1970: 0)
        let isCore = (record.plain["isCore"]?.int ?? 0) != 0 || record.id == TopicNote.coreID
        return TopicNote(id: record.id, title: title, body: body, updatedAt: updatedAt, isCore: isCore)
    }

    private func persistCache() {
        guard let source else { return }
        let all = state.withLock { Array($0.values.map(\.note)) }
        if let data = try? JSONEncoder().encode(all) {
            try? source.setLocalValue(data, for: Self.cacheKey)
        }
    }
}
