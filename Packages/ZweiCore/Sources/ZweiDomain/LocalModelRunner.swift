import Foundation

/// One conversation turn handed to an in-process local model runner (such as MLX Gemma 4).
public struct LocalChatTurn: Sendable, Hashable {
    public enum TurnRole: Sendable, Hashable {
        case user
        case assistant
        case tool(name: String)
    }

    public var role: TurnRole
    public var text: String

    public init(role: TurnRole, text: String) {
        self.role = role
        self.text = text
    }

    public init(chatRole: Role, text: String) {
        self.role = chatRole == .user ? .user : .assistant
        self.text = text
    }
}

/// Tool schema passed to an in-process local model runner.
public struct LocalToolSpec: Sendable, Hashable {
    public var name: String
    public var description: String
    /// Parameter name → description (all string-typed, matching `ChatTool`).
    public var parameters: [String: String]

    public init(name: String, description: String, parameters: [String: String]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// Streaming events yielded by a ``LocalModelRunner``.
public enum LocalStreamEvent: Sendable, Hashable {
    /// One incremental text chunk from the model.
    case delta(String)
    /// A tool invocation requested by the model.
    case toolCall(name: String, arguments: [String: String])
    /// Final token accounting emitted once one generation round finishes.
    case completed(tokensIn: Int, tokensOut: Int)
}

/// Port for running an on-device LLM directly inside Zwei (backed by MLX in the app target and a fake in tests).
public protocol LocalModelRunner: Sendable {
    /// Streams one generation round for `messages` using `model`, `systemPrompt`, and optional `tools`.
    func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn],
        tools: [LocalToolSpec]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error>
}
