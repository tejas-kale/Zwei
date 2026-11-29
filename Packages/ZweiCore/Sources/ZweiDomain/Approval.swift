import Foundation

/// One approval request's identity. An approval answers exactly one request, so it covers exactly one call.
public struct ApprovalID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String = UUID().uuidString) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A P2 chat's next call would go to OpenRouter: the approval card asks the user to approve or deny that one call.
///
/// The reply waits, still streaming, until `ChatEngine.approve(_:)` or `ChatEngine.deny(_:)` answers it, or the
/// reply is stopped.
public struct ApprovalRequest: Hashable, Sendable, Identifiable {
    public let id: ApprovalID
    public let chatID: ChatID
    /// The reply that waits for the answer.
    public let messageID: MessageID
    /// The model the call would go to (always an OpenRouter model, under zero data retention).
    public let model: ModelID
    /// Exactly what the call would send, oldest first: the chat's answered turns and tool results in context, then the
    /// prompt.
    public let transcript: [Turn]

    public struct Turn: Hashable, Sendable {
        public enum Role: Hashable, Sendable {
            case user
            case assistant
            case tool(name: String)
        }

        public var role: Role
        public var text: String

        public init(role: Role, text: String) {
            self.role = role
            self.text = text
        }
    }

    public init(id: ApprovalID = ApprovalID(), chatID: ChatID, messageID: MessageID, model: ModelID, transcript: [Turn]) {
        self.id = id
        self.chatID = chatID
        self.messageID = messageID
        self.model = model
        self.transcript = transcript
    }

    /// The provider's name as the card shows it, such as "OpenRouter".
    public var provider: String { model.providerName }
}

extension ModelID {
    /// The provider's name for people, such as "Apple" or "OpenRouter".
    public var providerName: String {
        switch provider {
        case "apple": "Apple"
        case Self.openRouterProvider: "OpenRouter"
        default: provider
        }
    }
}
