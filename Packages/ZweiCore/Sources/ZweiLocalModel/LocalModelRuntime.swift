import Foundation

/// A model that runs on this device: the Private Brain's engine.
///
/// The seam between Zwei and on-device inference. Its API uses Zwei's types only, so nothing outside the MLX adapter
/// (`ZweiLocalMLX.MLXLocalModelRuntime`) imports MLX. ZweiEngine adapts a runtime into a kit provider, as
/// `GeminiProvider` adapts Gemini; tests and previews use ``ScriptedLocalModelRuntime``.
///
/// Stopping a reply is cancelling the task that iterates ``generate(_:)``'s stream: the runtime must end generation
/// promptly when the stream terminates.
public protocol LocalModelRuntime: Sendable {
    /// Loads the weights into memory. Does nothing when already loaded. ``generate(_:)`` loads on demand too, so
    /// calling this first only moves the wait earlier (warming up).
    func load() async throws

    /// Frees the weights' memory. The next ``generate(_:)`` loads them again.
    func unload() async

    /// Generates a reply to `prompt`, streaming its text as it is produced and ending with the call's token usage.
    func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error>
}

/// What one local model call is asked: the system instructions and the conversation so far, oldest first. The last
/// message is the one to answer.
public struct LocalPrompt: Sendable, Hashable {
    public var instructions: String
    public var messages: [LocalMessage]
    /// Upper bound on the reply's tokens, if the caller sets one.
    public var maxOutputTokens: Int?

    public init(instructions: String = "", messages: [LocalMessage], maxOutputTokens: Int? = nil) {
        self.instructions = instructions
        self.messages = messages
        self.maxOutputTokens = maxOutputTokens
    }
}

/// One message in a ``LocalPrompt``.
public struct LocalMessage: Sendable, Hashable {
    public enum Role: String, Sendable, Hashable {
        case user, assistant
    }

    public var role: Role
    public var text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }

    public static func user(_ text: String) -> LocalMessage { LocalMessage(role: .user, text: text) }
    public static func assistant(_ text: String) -> LocalMessage { LocalMessage(role: .assistant, text: text) }
}

/// One step of a local reply as it streams.
public enum LocalGenerationEvent: Sendable, Hashable {
    /// More of the reply's text.
    case text(String)
    /// More of the model's reasoning, before or between its answer (shown nowhere yet; not part of the reply).
    case reasoning(String)
    /// The call's token usage, sent once at the end.
    case usage(LocalTokenUsage)
}

/// Token counts of one local model call.
public struct LocalTokenUsage: Sendable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int, outputTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

/// Why a local model call failed, in words fit for the reply's error.
public struct LocalModelError: Error, Sendable, Hashable, CustomStringConvertible {
    public var message: String

    public init(_ message: String) { self.message = message }

    public var description: String { message }
}
