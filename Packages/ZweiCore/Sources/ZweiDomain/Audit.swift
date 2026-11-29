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
