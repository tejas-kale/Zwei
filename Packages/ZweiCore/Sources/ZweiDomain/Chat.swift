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

/// How private a piece of text is. Higher is more private; tiers only ever compare upwards.
public enum Tier: Int, Codable, Sendable, Comparable, CaseIterable {
    /// Public.
    case p0 = 0
    /// Personal.
    case p1 = 1
    /// Sensitive.
    case p2 = 2

    public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

    public var name: String { "P\(rawValue)" }

    /// User-facing privacy label: Open (P1) or Private (P2).
    public var displayName: String {
        self == .p2 ? "Private" : "Open"
    }
}

/// Ordered routing steps a Private (P2) chat tries, configurable by the user in Settings.
public enum P2RouteStep: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case localGemma
    case appleOnDevice
    case macLMStudio
    case applePCC
    case openRouter

    public var id: String { rawValue }

    public static let defaultOrder: [P2RouteStep] = [
        .localGemma, .appleOnDevice, .macLMStudio, .applePCC, .openRouter,
    ]

    public var displayName: String {
        switch self {
        case .localGemma: "On-device · Gemma 4"
        case .appleOnDevice: "On-device · Apple"
        case .macLMStudio: "Mac · LM Studio"
        case .applePCC: "Apple Private Cloud Compute"
        case .openRouter: "OpenRouter (with approval)"
        }
    }
}

/// Which model wrote a reply: the provider (for example `apple`, `lmstudio`, `openrouter-zdr`) and its model id
/// (for example `on-device`, `private-cloud-compute`).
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

    /// The provider id of OpenRouter as Zwei registers it. Every model under it requires zero data retention.
    public static let openRouterProvider = "openrouter-zdr"

    /// An OpenRouter model, by its OpenRouter id (for example `anthropic/claude-sonnet-4.5`), always under zero data
    /// retention.
    public static func openRouter(_ model: String) -> ModelID { ModelID(provider: openRouterProvider, model: model) }

    /// The provider id of LM Studio running on the owner's Mac.
    public static let lmStudioProvider = "lmstudio"

    /// A model served by LM Studio on the owner's Mac (locally on macOS, or over Tailscale from iOS).
    public static func lmStudio(_ model: String) -> ModelID { ModelID(provider: lmStudioProvider, model: model) }

    /// The provider id of on-device MLX models running directly inside Zwei.
    public static let localProvider = "local"

    /// Gemma 4 E2B (4-bit MLX) running on-device on iOS.
    public static let gemma4E2B = ModelID(provider: localProvider, model: "gemma-4-e2b")

    /// Gemma 4 E4B (4-bit MLX) running on-device on macOS.
    public static let gemma4E4B = ModelID(provider: localProvider, model: "gemma-4-e4b")

    /// The default on-device Gemma 4 model for the current platform (E2B on iOS, E4B on macOS).
    public static var platformLocalGemma: ModelID {
        #if os(iOS)
            .gemma4E2B
        #else
            .gemma4E4B
        #endif
    }

    /// A short label for the UI, such as "On-device · Apple".
    public var displayName: String {
        switch (provider, model) {
        case ("apple", "on-device"): "On-device · Apple"
        case ("apple", "private-cloud-compute"): "Private Cloud Compute · Apple"
        case (Self.localProvider, "gemma-4-e2b"): "Gemma 4 E2B · On-device"
        case (Self.localProvider, "gemma-4-e4b"): "Gemma 4 E4B · On-device"
        case (Self.lmStudioProvider, _): "\(model) · Mac"
        case (Self.openRouterProvider, _): "\(model) · OpenRouter"
        default: "\(model) · \(provider)"
        }
    }
}

/// One chat in the chat list.
public struct ChatSummary: Hashable, Codable, Sendable, Identifiable {
    public let id: ChatID
    public var title: String
    public let createdAt: Date
    /// When the chat last changed (a message was added or it was renamed). The list sorts by this, newest first.
    public var updatedAt: Date
    /// The chat's taint: the highest tier of any message or tool result it has held. It only rises (through
    /// ``raiseTier(to:)``); a new chat starts at P1.
    public private(set) var tier: Tier
    /// Hidden from the sidebar once superseded by a forked conversation, while remaining on record in storage.
    public var isArchived: Bool

    public init(
        id: ChatID = ChatID(), title: String, createdAt: Date, updatedAt: Date? = nil, tier: Tier = .p1,
        isArchived: Bool = false
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.tier = tier
        self.isArchived = isArchived
    }

    /// Raises the chat's tier to `tier` if that is higher; never lowers it. Returns whether it rose.
    @discardableResult
    public mutating func raiseTier(to tier: Tier) -> Bool {
        guard tier > self.tier else { return false }
        self.tier = tier
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, tier, isArchived
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ChatID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        // Chats saved before taint existed start at P1; the engine raises them to their messages' labels on load.
        tier = try container.decodeIfPresent(Tier.self, forKey: .tier) ?? .p1
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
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
    /// The call would have gone to OpenRouter without requiring zero data retention, so it was never sent.
    case zeroRetentionRequired
    /// OpenRouter refused the call for a spending limit (no credits left, or a key's budget reached). Not retried
    /// automatically; the text is OpenRouter's message.
    case spendingLimit(String)
    /// Routing had no model this message may go to (for example no PCC entitlement and no OpenRouter models).
    case noModelAvailable
    /// The user denied sending this P2 chat to OpenRouter, so nothing was sent and there is no answer.
    case approvalDenied

    /// What the reply shows in place of an answer.
    public var message: String {
        switch self {
        case .timedOut: "The model took too long to answer"
        case .providerError(let detail): "Failed: \(detail)"
        case .interrupted: "Interrupted when Zwei closed"
        case .zeroRetentionRequired: "Not sent: OpenRouter must require zero data retention"
        case .spendingLimit(let detail): "OpenRouter spending limit reached, not retried: \(detail)"
        case .noModelAvailable: "No model this message may go to is set up"
        case .approvalDenied:
            "Not sent: you denied sending this sensitive chat to OpenRouter, and no on-device or private model could answer"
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

/// One tool result captured while writing an assistant reply. Stored encrypted when synced, and shown in any approval
/// card whose call would send this history to OpenRouter.
public struct ToolResultRecord: Hashable, Codable, Sendable {
    public var toolName: String
    public var text: String
    public var tier: Tier

    public init(toolName: String, text: String, tier: Tier) {
        self.toolName = toolName
        self.text = text
        self.tier = tier
    }
}

/// One message in a chat, as views render it.
public struct ChatMessage: Hashable, Codable, Sendable, Identifiable {
    public let id: MessageID
    public let chatID: ChatID
    public let role: Role
    public var text: String
    /// The privacy label the user sent the message with. User messages only.
    public var label: Tier?
    /// The model that wrote the reply. Assistant messages only; `nil` until the model is known.
    public var author: ModelID?
    public var status: MessageStatus
    public let createdAt: Date
    /// Tool results fetched while writing this reply. Stored encrypted when synced.
    public var toolResults: [ToolResultRecord]
    /// Emails cited by this reply. Stored encrypted when synced.
    public var citations: [EmailCitation]

    public init(
        id: MessageID = MessageID(), chatID: ChatID, role: Role, text: String, label: Tier? = nil, author: ModelID? = nil,
        status: MessageStatus, createdAt: Date, toolResults: [ToolResultRecord] = [], citations: [EmailCitation] = []
    ) {
        self.id = id
        self.chatID = chatID
        self.role = role
        self.text = text
        self.label = label
        self.author = author
        self.status = status
        self.createdAt = createdAt
        self.toolResults = toolResults
        self.citations = citations
    }

    private enum CodingKeys: String, CodingKey {
        case id, chatID, role, text, label, author, status, createdAt, toolResults, citations
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(MessageID.self, forKey: .id)
        chatID = try container.decode(ChatID.self, forKey: .chatID)
        role = try container.decode(Role.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        label = try container.decodeIfPresent(Tier.self, forKey: .label)
        author = try container.decodeIfPresent(ModelID.self, forKey: .author)
        status = try container.decode(MessageStatus.self, forKey: .status)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        toolResults = try container.decodeIfPresent([ToolResultRecord].self, forKey: .toolResults) ?? []
        citations = try container.decodeIfPresent([EmailCitation].self, forKey: .citations) ?? []
    }
}
