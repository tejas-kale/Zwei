import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

/// Context for one tool invocation, identifying the reply/request it belongs to.
public struct ToolContext: Sendable, Hashable {
    /// Stable across every tool call made while answering one user turn; changes on the next turn.
    public let requestID: MessageID
    public let chatID: ChatID

    public init(requestID: MessageID, chatID: ChatID) {
        self.requestID = requestID
        self.chatID = chatID
    }
}

/// The result of running a ``ChatTool``: the text returned to the model plus any structured email citations.
public struct ChatToolOutput: Hashable, Sendable {
    public var text: String
    public var citations: [EmailCitation]

    public init(text: String, citations: [EmailCitation] = []) {
        self.text = text
        self.citations = citations
    }
}

/// A tool the model may call, in Zwei's own terms (nothing outside the engine sees the kit's tools).
public struct ChatTool: Sendable {
    public var name: String
    public var description: String
    /// The tool's arguments, all strings, by name, with a description of each for the model. All required.
    public var parameters: [String: String]
    /// Runs the tool with its arguments and request context. Its result goes to the model as text; throwing gives
    /// the model an error result.
    public var execute: @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        run: @escaping @Sendable (_ arguments: [String: String]) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, _ in ChatToolOutput(text: try await run(arguments)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        execute: @escaping @Sendable (_ arguments: [String: String]) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, _ in try await execute(arguments) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        execute: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, context in ChatToolOutput(text: try await execute(arguments, context)) }
    }

    /// The kit tool: it runs ``execute`` and records the result (and its citations) against the reply in progress.
    func kitTool(calls: ToolCalls) -> Tool {
        let properties = JSONObject(
            uniqueKeysWithValues: parameters.map { ($0.key, JSONValue.object(JSONSchema.string($0.value).json)) })
        var schema: JSONObject = ["type": "object", "properties": .object(properties)]
        if !parameters.isEmpty { schema["required"] = .array(parameters.keys.sorted().map(JSONValue.string)) }
        let execute = execute
        let toolName = name
        return Tool(name, description: description, parameters: JSONSchema(schema), replay: .safe) {
            (arguments: [String: String], context: ToolCallContext) async throws -> ToolResult in
            let toolContext =
                calls.context(for: context.conversationId)
                ?? ToolContext(requestID: MessageID(), chatID: ChatID())
            await calls.notifyToolCalled(in: context.conversationId, name: toolName)
            let output = try await execute(arguments, toolContext)
            calls.recordResult(
                ToolResultRecord(toolName: toolName, text: output.text),
                citations: output.citations,
                in: context.conversationId)
            return ToolResult.text(output.text)
        }
    }
}

/// Which chat and reply each kit conversation's calls belong to, and the tool results and citations each call
/// gathered, so the engine can attach them to the reply when it settles.
final class ToolCalls: Sendable {
    private struct Call {
        var chat: ChatID
        var requestID: MessageID
    }

    private struct State {
        var calls: [ConversationID: Call] = [:]
        var results: [ConversationID: [ToolResultRecord]] = [:]
        var citations: [ConversationID: [EmailCitation]] = [:]
    }

    private let state = Mutex(State())
    /// Tells the engine a tool was called in a chat, so it can emit `ChatEvent.toolCalled`.
    private let onToolCalled = Mutex<(@Sendable (ChatID, String) async -> Void)?>(nil)

    func setOnToolCalled(_ handler: @escaping @Sendable (ChatID, String) async -> Void) {
        onToolCalled.withLock { $0 = handler }
    }

    func notifyToolCalled(in conversation: ConversationID, name: String) async {
        let chat = state.withLock { $0.calls[conversation]?.chat }
        if let chat { await onToolCalled.withLock({ $0 })?(chat, name) }
    }

    /// Declares the next calls in `conversation`.
    func expect(_ conversation: ConversationID, chat: ChatID, requestID: MessageID) {
        state.withLock {
            $0.calls[conversation] = Call(chat: chat, requestID: requestID)
            $0.results[conversation] = []
            $0.citations[conversation] = []
        }
    }

    /// Returns the tool context (request and chat) for `conversation`.
    func context(for conversation: ConversationID) -> ToolContext? {
        state.withLock { state in
            state.calls[conversation].map { ToolContext(requestID: $0.requestID, chatID: $0.chat) }
        }
    }

    /// Records a tool result and any citations produced during `conversation`'s current call.
    func recordResult(_ result: ToolResultRecord, citations: [EmailCitation], in conversation: ConversationID) {
        state.withLock {
            $0.results[conversation, default: []].append(result)
            for citation in citations where !$0.citations[conversation, default: []].contains(citation) {
                $0.citations[conversation, default: []].append(citation)
            }
        }
    }

    /// Takes the tool results and deduplicated citations recorded during `conversation`'s last call.
    func takeResults(_ conversation: ConversationID) -> (results: [ToolResultRecord], citations: [EmailCitation]) {
        state.withLock {
            let results = $0.results.removeValue(forKey: conversation) ?? []
            let citations = $0.citations.removeValue(forKey: conversation) ?? []
            return (results, citations)
        }
    }
}
