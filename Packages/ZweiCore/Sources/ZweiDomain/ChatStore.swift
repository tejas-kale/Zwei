import Foundation

/// A chat as a ``ChatStore`` keeps it.
public struct StoredChat: Hashable, Codable, Sendable {
    public var summary: ChatSummary
    /// Oldest first.
    public var messages: [ChatMessage]
    /// The engine's handle on its per-device working state for this chat (the kit conversation id). Opaque outside
    /// the engine, and device-local: a synced store must not copy it to other devices.
    public var workingState: String?

    public init(summary: ChatSummary, messages: [ChatMessage] = [], workingState: String? = nil) {
        self.summary = summary
        self.messages = messages
        self.workingState = workingState
    }
}

/// Where chats live. The chat engine is its only writer.
///
/// ``JSONFileChatStore`` keeps chats on one device; ZweiCloud's `SyncedChatStore` wraps it to sync them through iCloud.
public protocol ChatStore: Sendable {
    /// Every stored chat, in no particular order.
    func loadChats() async throws -> [StoredChat]
    /// Inserts or replaces a chat.
    func save(_ chat: StoredChat) async throws
    /// Removes a chat. Removing a chat that does not exist does nothing.
    func delete(_ id: ChatID) async throws
}

/// A store that forgets everything when it is released. For tests and previews.
public actor InMemoryChatStore: ChatStore {
    private var chats: [ChatID: StoredChat]

    public init(_ chats: [StoredChat] = []) {
        self.chats = Dictionary(uniqueKeysWithValues: chats.map { ($0.summary.id, $0) })
    }

    public func loadChats() -> [StoredChat] { Array(chats.values) }
    public func save(_ chat: StoredChat) { chats[chat.summary.id] = chat }
    public func delete(_ id: ChatID) { chats[id] = nil }
}

/// One JSON file per chat in a directory, written atomically.
public actor JSONFileChatStore: ChatStore {
    private let directory: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public init(directory: URL) {
        self.directory = directory
    }

    public func loadChats() throws -> [StoredChat] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try decoder.decode(StoredChat.self, from: Data(contentsOf: $0)) }
    }

    public func save(_ chat: StoredChat) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(chat).write(to: file(for: chat.summary.id), options: .atomic)
    }

    public func delete(_ id: ChatID) throws {
        let url = file(for: id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func file(for id: ChatID) -> URL {
        // Chat ids are UUIDs; keep only filename-safe characters in case one is not.
        let safe = id.rawValue.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return directory.appendingPathComponent("\(safe).json")
    }
}
