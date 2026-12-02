import Foundation
import Synchronization
import ZweiDomain

/// A Markdown document on one subject in Zwei's long-term memory, written by the Writer or edited by hand.
///
/// Every claim cites Source entries; notes may link to other notes with `[[Title]]`. Core is the one size-bounded
/// Topic note always in context (`isCore == true`).
public struct TopicNote: Hashable, Codable, Sendable, Identifiable {
    /// Stable identifier (slug or name, e.g. `"core"`, `"berlin-flat"`).
    public let id: String
    /// Human-readable title (e.g. `"Core"`, `"Berlin flat"`).
    public var title: String
    /// Markdown body.
    public var body: String
    /// When this note was last updated.
    public var updatedAt: Date
    /// Whether this note is Core.
    public var isCore: Bool

    public init(id: String, title: String, body: String, updatedAt: Date, isCore: Bool = false) {
        self.id = id
        self.title = title
        self.body = body
        self.updatedAt = updatedAt
        self.isCore = isCore
    }

    /// A one-line summary of the note: its first non-empty, non-heading line, trimmed to a short preview.
    public var summary: String {
        let lines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let candidate = lines.first { !$0.hasPrefix("#") } ?? lines.first ?? ""
        return SourceRecall.trimSnippet(candidate, limit: 140)
    }
}

/// Read-only access to Topic notes and Core. Until the Writer (#56) lands, ``EmptyNoteStore`` backs it.
public protocol NoteStore: Sendable {
    /// Core, if it exists yet.
    func core() throws -> TopicNote?
    /// All Topic notes other than Core.
    func topicNotes() throws -> [TopicNote]
    /// Looks up a note (including Core) by id or title, case-insensitively.
    func note(named name: String) throws -> TopicNote?
}

extension NoteStore {
    /// Every note in the store: Core (when present) followed by all Topic notes.
    public func allNotes() throws -> [TopicNote] {
        var result: [TopicNote] = []
        if let core = try core() { result.append(core) }
        result.append(contentsOf: try topicNotes())
        return result
    }
}

/// A ``NoteStore`` with no notes. Default before the Writer exists.
public struct EmptyNoteStore: NoteStore, Hashable, Sendable {
    public init() {}
    public func core() throws -> TopicNote? { nil }
    public func topicNotes() throws -> [TopicNote] { [] }
    public func note(named name: String) throws -> TopicNote? { nil }
}

/// An in-memory ``NoteStore`` for tests and previews.
public final class InMemoryNoteStore: NoteStore, Sendable {
    private let notes: Mutex<[TopicNote]>

    public init(notes: [TopicNote] = []) {
        self.notes = Mutex(notes)
    }

    public func replaceAll(_ notes: [TopicNote]) {
        self.notes.withLock { $0 = notes }
    }

    public func core() throws -> TopicNote? {
        notes.withLock { $0.first(where: \.isCore) }
    }

    public func topicNotes() throws -> [TopicNote] {
        notes.withLock { $0.filter { !$0.isCore } }
    }

    public func note(named name: String) throws -> TopicNote? {
        let query = Self.normalise(name)
        guard !query.isEmpty else { return nil }
        return notes.withLock { list in
            list.first { Self.normalise($0.id) == query || Self.normalise($0.title) == query }
        }
    }

    static func normalise(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
