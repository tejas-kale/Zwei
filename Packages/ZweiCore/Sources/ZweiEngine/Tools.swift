import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

extension ChatTool {
    /// The kit tool: it runs ``execute`` and records the result (and its citations) against the Turn in progress.
    func kitTool(calls: ToolCalls) -> Tool {
        let properties = JSONObject(
            uniqueKeysWithValues: parameters.map { ($0.key, JSONValue.object(JSONSchema.string($0.value).json)) })
        var schema: JSONObject = ["type": "object", "properties": .object(properties)]
        if !parameters.isEmpty { schema["required"] = .array(parameters.keys.sorted().map(JSONValue.string)) }
        let execute = execute
        let toolName = name
        return Tool(name, description: description, parameters: JSONSchema(schema), replay: .safe) {
            (arguments: [String: String], context: ToolCallContext) async throws -> ToolResult in
            let toolContext = calls.context(for: context.conversationId) ?? ToolContext(turn: SourceEntryID())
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

/// Which Turn each kit conversation's calls belong to, and the tool results and citations each Turn gathered, so the
/// runner can put them on the reply when the Turn ends.
final class ToolCalls: Sendable {
    private struct State {
        var turns: [ConversationID: SourceEntryID] = [:]
        var results: [ConversationID: [ToolResultRecord]] = [:]
        var citations: [ConversationID: [EmailCitation]] = [:]
    }

    private let state = Mutex(State())
    /// Tells the runner a tool was called, so it can emit `TurnEvent.toolCalled`.
    private let onToolCalled = Mutex<(@Sendable (SourceEntryID, String) async -> Void)?>(nil)

    func setOnToolCalled(_ handler: @escaping @Sendable (SourceEntryID, String) async -> Void) {
        onToolCalled.withLock { $0 = handler }
    }

    func notifyToolCalled(in conversation: ConversationID, name: String) async {
        let turn = state.withLock { $0.turns[conversation] }
        if let turn { await onToolCalled.withLock({ $0 })?(turn, name) }
    }

    /// Declares the next calls in `conversation` part of `turn`.
    func expect(_ conversation: ConversationID, turn: SourceEntryID) {
        state.withLock {
            $0.turns[conversation] = turn
            $0.results[conversation] = []
            $0.citations[conversation] = []
        }
    }

    func context(for conversation: ConversationID) -> ToolContext? {
        state.withLock { $0.turns[conversation].map(ToolContext.init(turn:)) }
    }

    /// Records a tool result and any citations produced during `conversation`'s current Turn.
    func recordResult(_ result: ToolResultRecord, citations: [EmailCitation], in conversation: ConversationID) {
        state.withLock {
            $0.results[conversation, default: []].append(result)
            for citation in citations where !$0.citations[conversation, default: []].contains(citation) {
                $0.citations[conversation, default: []].append(citation)
            }
        }
    }

    /// Takes the tool results and deduplicated citations recorded during `conversation`'s last Turn.
    func takeResults(_ conversation: ConversationID) -> (results: [ToolResultRecord], citations: [EmailCitation]) {
        state.withLock {
            let results = $0.results.removeValue(forKey: conversation) ?? []
            let citations = $0.citations.removeValue(forKey: conversation) ?? []
            return (results, citations)
        }
    }
}
