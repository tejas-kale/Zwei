import Foundation
import ZweiDomain

/// Snapshot of the chat store's iCloud sync state for diagnostics and Settings UI.
public struct CloudSyncStatus: Sendable, Equatable {
    public var lastSyncedAt: Date?
    public var hasPendingChanges: Bool
    public var lastError: String?

    public init(lastSyncedAt: Date? = nil, hasPendingChanges: Bool = false, lastError: String? = nil) {
        self.lastSyncedAt = lastSyncedAt
        self.hasPendingChanges = hasPendingChanges
        self.lastError = lastError
    }
}

/// A ``ChatStore`` that keeps chats on this device and syncs them through the iCloud private database.
///
/// - The local store is this device's copy; it alone keeps each chat's working state (the kit's per-device
///   conversation), which never reaches the cloud.
/// - Every save pushes the chat's changed records; a failed push (offline, no iCloud account) is kept and retried
///   with the next save or load.
/// - ``loadChats()`` first pulls the other devices' changes into the local copy, then seeds any pre-existing local
///   chats that have not yet reached the cloud. When another device changed a chat's messages, the chat's working
///   state is cleared, so the engine rebuilds it from the synced history.
public actor SyncedChatStore: ChatStore {
    private let local: any ChatStore
    private let cloud: any CloudDatabase
    private var token: CloudChangeToken?
    /// What the cloud holds, as far as this device knows: the records it pushed or pulled last.
    private var known: [CloudRecordID: CloudRecord] = [:]
    private var pendingSaves: [CloudRecordID: CloudRecord] = [:]
    private var pendingDeletes: Set<CloudRecordID> = []
    /// Messages pulled before their chat's record, by chat.
    private var orphans: [ChatID: [ChatMessage]] = [:]
    private var seededLocal = false
    private var lastSyncedAt: Date?
    private var lastError: String?

    public init(local: any ChatStore, cloud: any CloudDatabase) {
        self.local = local
        self.cloud = cloud
    }

    /// Whether some changes have not reached the cloud yet.
    public var hasPendingChanges: Bool { !pendingSaves.isEmpty || !pendingDeletes.isEmpty }

    /// Current iCloud sync status for display in Settings.
    public var status: CloudSyncStatus {
        CloudSyncStatus(lastSyncedAt: lastSyncedAt, hasPendingChanges: hasPendingChanges, lastError: lastError)
    }

    // MARK: ChatStore

    public func loadChats() async throws -> [StoredChat] {
        await flush()
        do {
            try await pull()
            if !seededLocal {
                seededLocal = true
                let localChats = try await local.loadChats()
                for chat in localChats {
                    for record in ChatRecords.records(for: chat)
                    where known[record.id] == nil && pendingSaves[record.id] == nil {
                        pendingSaves[record.id] = record
                    }
                }
                await flush()
            }
            if !hasPendingChanges {
                lastSyncedAt = Date()
                lastError = nil
            }
        } catch {
            lastError = error.localizedDescription
        }
        return try await local.loadChats()
    }

    public func save(_ chat: StoredChat) async throws {
        try await local.save(chat)
        for record in ChatRecords.records(for: chat) where known[record.id] != record {
            pendingSaves[record.id] = record
            pendingDeletes.remove(record.id)
        }
        await flush()
    }

    public func delete(_ id: ChatID) async throws {
        let messages = try await local.loadChats().first { $0.summary.id == id }?.messages ?? []
        try await local.delete(id)
        var doomed: Set<CloudRecordID> = [ChatRecords.id(of: id)]
        doomed.formUnion(messages.map { ChatRecords.id(of: $0.id) })
        doomed.formUnion(known.values.filter { ChatRecords.chatID(of: $0) == id }.map(\.id))
        for record in doomed { pendingSaves[record] = nil }
        pendingDeletes.formUnion(doomed)
        orphans[id] = nil
        await flush()
    }

    // MARK: Sync

    private func flush() async {
        guard hasPendingChanges else { return }
        let saving = Array(pendingSaves.values)
        let deleting = Array(pendingDeletes)
        do {
            try await cloud.modify(saving: saving, deleting: deleting)
        } catch {
            lastError = error.localizedDescription
            return
        }
        for record in saving where pendingSaves[record.id] == record {
            known[record.id] = record
            pendingSaves[record.id] = nil
        }
        for id in deleting {
            known[id] = nil
            pendingDeletes.remove(id)
        }
        if !hasPendingChanges {
            lastSyncedAt = Date()
            lastError = nil
        }
    }

    /// Applies the cloud's changes since the last pull to the local store.
    private func pull() async throws {
        let changes = try await cloud.changes(since: token)
        var summaries: [ChatID: ChatSummary] = [:]
        var messages: [ChatID: [ChatMessage]] = [:]
        for record in changes.saved where known[record.id] != record && pendingSaves[record.id] == nil {
            known[record.id] = record
            if let summary = ChatRecords.summary(from: record) {
                summaries[summary.id] = summary
            } else if let message = ChatRecords.message(from: record) {
                messages[message.chatID, default: []].append(message)
            }
        }
        var deletedChats: Set<ChatID> = []
        var deletedMessages: Set<MessageID> = []
        for id in changes.deleted where !pendingSaves.keys.contains(id) {
            known[id] = nil
            switch id.type {
            case ChatRecords.chatType: deletedChats.insert(ChatID(id.name))
            case ChatRecords.messageType: deletedMessages.insert(MessageID(id.name))
            default: break
            }
        }

        var chats = Dictionary(uniqueKeysWithValues: try await local.loadChats().map { ($0.summary.id, $0) })
        for chat in deletedChats where chats[chat] != nil {
            try await local.delete(chat)
            chats[chat] = nil
        }
        for (id, incoming) in messages { orphans[id, default: []].append(contentsOf: incoming) }
        for id in Set(summaries.keys).union(orphans.keys).union(chats.keys) {
            guard !deletedChats.contains(id) else {
                orphans[id] = nil
                continue
            }
            guard var chat = chats[id] ?? summaries[id].map({ StoredChat(summary: $0) }) else { continue }
            let before = chat
            if var summary = summaries[id], summary.updatedAt >= chat.summary.updatedAt || chats[id] == nil {
                // A chat's tier only rises, whichever device's copy is newer.
                summary.raiseTier(to: chat.summary.tier)
                chat.summary = summary
            } else if let summary = summaries[id] {
                chat.summary.raiseTier(to: summary.tier)
            }
            let historyChanged = Self.merge(orphans.removeValue(forKey: id) ?? [], removing: deletedMessages, into: &chat)
            if historyChanged { chat.workingState = nil }
            if chats[id] == nil || chat != before { try await local.save(chat) }
        }
        token = changes.token
    }

    /// Merges another device's messages into a chat. Returns whether the chat's history changed, which makes this
    /// device's working state stale.
    private static func merge(_ incoming: [ChatMessage], removing deleted: Set<MessageID>, into chat: inout StoredChat)
        -> Bool
    {
        var changed = false
        let kept = chat.messages.filter { !deleted.contains($0.id) }
        if kept.count != chat.messages.count {
            chat.messages = kept
            changed = true
        }
        for message in incoming {
            if let index = chat.messages.firstIndex(where: { $0.id == message.id }) {
                let existing = chat.messages[index]
                // A reply this device is still writing is newer than any copy elsewhere.
                guard existing.status != .streaming, !sameContent(existing, message) else { continue }
                chat.messages[index] = message
            } else {
                chat.messages.append(message)
            }
            changed = true
        }
        if changed {
            chat.messages = chat.messages.enumerated().sorted {
                ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset)
            }.map(\.element)
        }
        return changed
    }

    /// Whether two copies of a message say the same thing. Timestamps are ignored, as CloudKit may round them.
    private static func sameContent(_ a: ChatMessage, _ b: ChatMessage) -> Bool {
        (a.text, a.role, a.label, a.author, a.status) == (b.text, b.role, b.label, b.author, b.status)
            && a.toolResults == b.toolResults && a.citations == b.citations
    }
}
