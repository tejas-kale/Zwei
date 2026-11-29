import Foundation

/// One conversation turn handed to an in-process local model runner (such as MLX Gemma 4).
public struct LocalChatTurn: Sendable, Hashable {
    public var role: Role
    public var text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

/// Streaming events yielded by a ``LocalModelRunner``.
public enum LocalStreamEvent: Sendable, Hashable {
    /// One incremental text chunk from the model.
    case delta(String)
    /// Final token accounting emitted once generation finishes.
    case completed(tokensIn: Int, tokensOut: Int)
}

/// Port for running an on-device LLM directly inside Zwei (backed by MLX in the app target and a fake in tests).
public protocol LocalModelRunner: Sendable {
    /// Streams a reply for `messages` using `model` and `systemPrompt`.
    func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error>
}
