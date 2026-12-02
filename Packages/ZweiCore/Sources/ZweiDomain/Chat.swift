import Foundation

/// A chat's identity. Stable across devices once chats sync.
public struct ChatID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String = UUID().uuidString) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A message's identity.
public struct MessageID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String = UUID().uuidString) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// Which model wrote a reply: the provider (for example `apple`) and its model id (for example `on-device`).
public struct ModelID: Hashable, Codable, Sendable, CustomStringConvertible {
    public var provider: String
    public var model: String

    public init(provider: String, model: String) {
        self.provider = provider
        self.model = model
    }

    public var description: String { "\(provider)/\(model)" }

    /// Apple's on-device model, through the kit's Foundation Models provider.
    public static let appleOnDevice = ModelID(provider: "apple", model: "on-device")
    /// Apple's Private Cloud Compute, through the kit's Foundation Models provider.
    public static let applePrivateCloudCompute = ModelID(provider: "apple", model: "private-cloud-compute")

    /// A short label for the UI, such as "On-device · Apple".
    public var displayName: String {
        switch (provider, model) {
        case ("apple", "on-device"): "On-device · Apple"
        case ("apple", "private-cloud-compute"): "Private Cloud Compute · Apple"
        default: "\(model) · \(provider)"
        }
    }
}

/// One chat. A stub until the single Chat lands on Source.
public struct ChatSummary: Hashable, Codable, Sendable, Identifiable {
    public let id: ChatID
    public var title: String
    public let createdAt: Date
    /// When the chat last changed (a message was added or it was renamed).
    public var updatedAt: Date

    public init(id: ChatID = ChatID(), title: String, createdAt: Date, updatedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

public enum Role: String, Codable, Sendable {
    case user, assistant
}

/// Why a reply has no (complete) answer.
public enum ReplyFailure: Hashable, Codable, Sendable {
    /// The provider call ran past the engine's watchdog (``CallTimeout``).
    case timedOut
    /// The provider reported an error; the text is its message.
    case providerError(String)
    /// The app stopped while the reply was being written.
    case interrupted

    /// What the reply shows in place of an answer.
    public var message: String {
        switch self {
        case .timedOut: "The model took too long to answer"
        case .providerError(let detail): "Failed: \(detail)"
        case .interrupted: "Interrupted when Zwei closed"
        }
    }
}

public enum MessageStatus: Hashable, Codable, Sendable {
    /// A reply still being written. User messages are never streaming.
    case streaming
    case complete
    /// The user stopped the reply; any text so far is kept.
    case stopped
    case failed(ReplyFailure)

    /// Whether ``ChatEngine/retry(in:)`` can answer this reply again.
    public var isRetryable: Bool {
        switch self {
        case .stopped, .failed: true
        case .streaming, .complete: false
        }
    }
}

/// One email cited by an assistant reply that read Gmail.
public struct EmailCitation: Hashable, Codable, Sendable {
    public var messageID: String
    public var sender: String
    public var subject: String
    public var date: String

    public init(messageID: String, sender: String, subject: String, date: String) {
        self.messageID = messageID
        self.sender = sender
        self.subject = subject
        self.date = date
    }
}

/// One tool result captured while writing an assistant reply.
public struct ToolResultRecord: Hashable, Codable, Sendable {
    public var toolName: String
    public var text: String

    public init(toolName: String, text: String) {
        self.toolName = toolName
        self.text = text
    }
}

/// One message in a chat, as views render it.
public struct ChatMessage: Hashable, Codable, Sendable, Identifiable {
    public let id: MessageID
    public let chatID: ChatID
    public let role: Role
    public var text: String
    /// The model that wrote the reply. Assistant messages only; `nil` until the model is known.
    public var author: ModelID?
    public var status: MessageStatus
    public let createdAt: Date
    /// Tool results fetched while writing this reply.
    public var toolResults: [ToolResultRecord]
    /// Emails cited by this reply.
    public var citations: [EmailCitation]

    public init(
        id: MessageID = MessageID(), chatID: ChatID, role: Role, text: String, author: ModelID? = nil,
        status: MessageStatus, createdAt: Date, toolResults: [ToolResultRecord] = [], citations: [EmailCitation] = []
    ) {
        self.id = id
        self.chatID = chatID
        self.role = role
        self.text = text
        self.author = author
        self.status = status
        self.createdAt = createdAt
        self.toolResults = toolResults
        self.citations = citations
    }
}
