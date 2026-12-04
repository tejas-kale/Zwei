import Foundation

/// Puts a model's weights into memory and takes them out again: what ``LocalModelManager`` drives so the model stays
/// in memory only while it's in use.
public protocol LocalModelLoader: Sendable {
    /// Loads the weights into memory. Does nothing when already loaded. A runtime's `generate` loads on demand too,
    /// so calling this first only moves the wait earlier (warming up).
    func load() async throws

    /// Frees the weights' memory. The next load reads them again.
    func unload() async
}

/// A model that runs on this device: the Private Brain's engine.
///
/// The seam between Zwei and on-device inference. Its API uses Zwei's types only, so nothing outside the MLX adapter
/// (`ZweiLocalMLX.MLXLocalModelRuntime`) imports MLX. ZweiEngine adapts a runtime into a kit provider, as
/// `GeminiProvider` adapts Gemini; tests and previews use ``ScriptedLocalModelRuntime``.
///
/// Stopping a reply is cancelling the task that iterates ``generate(_:)``'s stream: the runtime must end generation
/// promptly when the stream terminates.
public protocol LocalModelRuntime: LocalModelLoader {
    /// Generates a reply to `prompt`, streaming its text as it is produced and ending with the call's token usage.
    func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error>
}

/// What one local model call is asked: the system instructions, the tools it may call and the conversation so far,
/// oldest first. The last message is the one to answer (a user message, or a tool's result to carry on from).
public struct LocalPrompt: Sendable, Hashable {
    public var instructions: String
    public var messages: [LocalMessage]
    /// The tools the model may call. The runtime renders them in the model's own tool-call format (its chat template).
    public var tools: [LocalToolDefinition]
    /// Upper bound on the reply's tokens, if the caller sets one.
    public var maxOutputTokens: Int?

    public init(
        instructions: String = "", messages: [LocalMessage], tools: [LocalToolDefinition] = [],
        maxOutputTokens: Int? = nil
    ) {
        self.instructions = instructions
        self.messages = messages
        self.tools = tools
        self.maxOutputTokens = maxOutputTokens
    }
}

/// A tool a local model may call: its name, what it does, and its parameters as a JSON Schema object.
public struct LocalToolDefinition: Sendable, Hashable {
    public var name: String
    public var description: String
    /// The parameters' JSON Schema, as JSON text (an object schema).
    public var parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

/// One tool call a local model asked for: which tool, and its arguments as a JSON object.
public struct LocalToolCall: Sendable, Hashable {
    /// Pairs the call with its result (``LocalMessage/toolCallID``).
    public var id: String
    public var name: String
    /// The arguments as JSON text. A runtime passes on what the model wrote; Zwei rejects anything that is not a JSON
    /// object, or names a tool it wasn't offered, as a malformed call.
    public var argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// One message in a ``LocalPrompt``.
public struct LocalMessage: Sendable, Hashable {
    public enum Role: String, Sendable, Hashable {
        /// The user's words.
        case user
        /// The model's earlier reply: its text and any tool calls it made.
        case assistant
        /// A tool's result, answering the assistant's call ``LocalMessage/toolCallID``.
        case tool
    }

    public var role: Role
    public var text: String
    /// The tool calls an assistant message made, in order.
    public var toolCalls: [LocalToolCall]
    /// For a tool result: the call it answers.
    public var toolCallID: String?
    /// For a tool result: the tool that produced it.
    public var toolName: String?

    public init(
        role: Role, text: String, toolCalls: [LocalToolCall] = [], toolCallID: String? = nil, toolName: String? = nil
    ) {
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
    }

    public static func user(_ text: String) -> LocalMessage { LocalMessage(role: .user, text: text) }
    public static func assistant(_ text: String, toolCalls: [LocalToolCall] = []) -> LocalMessage {
        LocalMessage(role: .assistant, text: text, toolCalls: toolCalls)
    }
    public static func tool(_ text: String, callID: String, name: String) -> LocalMessage {
        LocalMessage(role: .tool, text: text, toolCallID: callID, toolName: name)
    }
}

/// One step of a local reply as it streams.
public enum LocalGenerationEvent: Sendable, Hashable {
    /// More of the reply's text.
    case text(String)
    /// More of the model's reasoning, before or between its answer (shown nowhere yet; not part of the reply).
    case reasoning(String)
    /// A tool call the model asked for. After its calls the model stops; the engine runs them (under the Write rules)
    /// and asks again with their results.
    case toolCall(LocalToolCall)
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
