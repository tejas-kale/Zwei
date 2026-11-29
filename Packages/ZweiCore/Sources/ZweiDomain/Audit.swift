import Foundation

/// What a model call was for.
public enum ModelCallKind: String, Codable, Sendable, CaseIterable {
    /// The on-device classifier labelling a message's tier.
    case classify
    /// A chat reply.
    case chat
    /// An email summary.
    case summarise
}

/// One model call, as the audit log keeps it: where the call went and how big it was, never what it said.
///
/// There are deliberately no content fields (no prompt, reply, title, chat or message id): the log shows what saw
/// what, without becoming a second copy of the chats.
public struct AuditRecord: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public var time: Date
    /// The tier of the text the model was sent.
    public var tier: Tier
    public var kind: ModelCallKind
    /// The model and its provider, for example `openrouter-zdr` / `anthropic/claude-sonnet-4.5`.
    public var model: ModelID
    /// Whether the provider was bound not to keep the request: Apple's models, and OpenRouter (whose every request
    /// Zwei sends with `provider.zdr`).
    public var zeroRetention: Bool
    public var tokensIn: Int
    public var tokensOut: Int
    /// Whether the call produced an answer.
    public var succeeded: Bool

    public init(
        id: UUID = UUID(), time: Date, tier: Tier, kind: ModelCallKind, model: ModelID, zeroRetention: Bool,
        tokensIn: Int, tokensOut: Int, succeeded: Bool
    ) {
        self.id = id
        self.time = time
        self.tier = tier
        self.kind = kind
        self.model = model
        self.zeroRetention = zeroRetention
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.succeeded = succeeded
    }
}

/// Where audit records go. Every model call is appended, whoever makes it (the chat engine, the classifier, the
/// summariser).
public protocol AuditLog: Sendable {
    func append(_ record: AuditRecord) async throws
    /// Every record, oldest first.
    func records() async throws -> [AuditRecord]
}

/// An audit log that forgets everything when it is released. For tests and previews.
public actor InMemoryAuditLog: AuditLog {
    private var stored: [AuditRecord]

    public init(_ records: [AuditRecord] = []) { stored = records }

    public func append(_ record: AuditRecord) { stored.append(record) }
    public func records() -> [AuditRecord] { stored }
}

/// An audit log on disk: one JSON record per line, appended. Local to the device until sync carries it.
public actor JSONLinesAuditLog: AuditLog {
    private let file: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public init(file: URL) { self.file = file }

    public func append(_ record: AuditRecord) throws {
        let line = try encoder.encode(record) + Data("\n".utf8)
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    public func records() throws -> [AuditRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let decoder = JSONDecoder()
        return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(AuditRecord.self, from: Data($0))
        }
    }
}

/// What the audit log screen shows: records of one tier, one provider, or both.
public struct AuditFilter: Hashable, Sendable {
    /// `nil` shows every tier.
    public var tier: Tier?
    /// A provider id (for example `apple` or `openrouter-zdr`); `nil` shows every provider.
    public var provider: String?

    public init(tier: Tier? = nil, provider: String? = nil) {
        self.tier = tier
        self.provider = provider
    }

    public func apply(to records: [AuditRecord]) -> [AuditRecord] {
        records.filter { record in
            (tier == nil || record.tier == tier) && (provider == nil || record.model.provider == provider)
        }
    }

    /// The providers the records mention, sorted, for the provider filter's choices.
    public static func providers(in records: [AuditRecord]) -> [String] {
        Set(records.map(\.model.provider)).sorted()
    }
}
