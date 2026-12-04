import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain
import ZweiSource

extension ChatTool {
    /// The kit tool: runs ``execute``, persists any returned ``ItemDraft``s into Source (one ``EntryKind/toolCall``
    /// entry pointing at the Turn plus one ``EntryKind/item`` entry per Item pointing at the tool call, with shared
    /// full text stored once per version), and returns details, preview and Item IDs to the Brain.
    func kitTool(
        calls: ToolCalls, source: SourceStore, activity: ActivityRecorder? = nil, writes: TurnWriteCoordinator? = nil,
        callSource: CallSource = .chat, callReference: CallReference? = nil, runAttempt: Int? = nil
    ) -> Tool {
        let properties = JSONObject(
            uniqueKeysWithValues: parameters.map { ($0.key, JSONValue.object(JSONSchema.string($0.value).json)) })
        var schema: JSONObject = ["type": "object", "properties": .object(properties)]
        let required = Set(parameters.keys).subtracting(optionalParameters)
        if !required.isEmpty { schema["required"] = .array(required.sorted().map(JSONValue.string)) }
        let execute = execute
        let toolName = name
        let connectorService = ActivityRecorder.connectorService(for: toolName)
        return Tool(name, description: description, parameters: JSONSchema(schema), replay: replaySafe ? .safe : .unsafe) {
            (arguments: [String: String], context: ToolCallContext) async throws -> ToolResult in
            let toolContext = calls.context(for: context.conversationId) ?? ToolContext(turn: SourceEntryID())
            await calls.notifyToolCalled(in: context.conversationId, name: toolName)
            let startedAt = ContinuousClock.now
            let output: ChatToolOutput
            do {
                output = try await execute(arguments, toolContext)
                if let connectorService {
                    // X reads cost quota per post; Reminders reads (EventKit, on the device) cost none.
                    let quotaCost: Int? =
                        if connectorService == "x" && !output.items.isEmpty {
                            output.items.count
                        } else if connectorService == "reminders" {
                            0
                        } else {
                            nil
                        }
                    activity?.recordConnectorCall(
                        service: connectorService,
                        operation: toolName,
                        source: callSource,
                        reference: callReference ?? .turn(toolContext.turn),
                        quotaCost: quotaCost,
                        latencyMs: ActivityRecorder.elapsedMs(since: startedAt),
                        outcome: .succeeded
                    )
                }
            } catch {
                if let connectorService {
                    activity?.recordConnectorCall(
                        service: connectorService,
                        operation: toolName,
                        source: callSource,
                        reference: callReference ?? .turn(toolContext.turn),
                        quotaCost: connectorService == "reminders" ? 0 : nil,
                        latencyMs: ActivityRecorder.elapsedMs(since: startedAt),
                        outcome: .failed(reason: ActivityRecorder.sanitizedFailureReason(String(describing: error)))
                    )
                }
                throw error
            }

            let modelText: String
            if !output.items.isEmpty {
                let callSummary = Self.toolCallText(toolName: toolName, arguments: arguments)
                let toolCallEntry = try source.append(
                    NewEntry(
                        kind: .toolCall,
                        target: toolContext.turn,
                        text: callSummary,
                        toolCall: ToolCallPayload(toolName: toolName, arguments: arguments, runAttempt: runAttempt)
                    ))
                var stored: [ItemSummaryFormatter.StoredItem] = []
                stored.reserveCapacity(output.items.count)
                for draft in output.items {
                    let content = ItemContent.make(
                        service: draft.service,
                        serviceID: draft.serviceID,
                        fullText: draft.fullText,
                        url: draft.url
                    )
                    try source.saveItemContent(content)
                    let payload = ItemPayload(
                        service: draft.service,
                        kind: draft.kind,
                        serviceID: draft.serviceID,
                        versionID: content.versionID,
                        title: draft.title,
                        subtitle: draft.subtitle,
                        details: draft.details,
                        preview: draft.preview,
                        url: draft.url,
                        attachments: draft.attachments,
                        isTruncated: content.isTruncated,
                        fullTextBytes: content.byteCount
                    )
                    let searchableText = [draft.title, draft.subtitle, draft.preview]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    let itemEntry = try source.append(
                        NewEntry(
                            kind: .item,
                            target: toolCallEntry.id,
                            text: searchableText,
                            item: payload
                        ))
                    stored.append(
                        ItemSummaryFormatter.StoredItem(
                            entry: itemEntry,
                            payload: payload,
                            pageCount: ItemPaging.pageCount(of: content.text)
                        ))
                }
                modelText = ItemSummaryFormatter.format(items: stored, footer: output.footer)
                let read = stored.map { (id: $0.entry.id, payload: $0.payload) }
                calls.recordItems(read, in: context.conversationId)
                writes?.recordReadItems(read, in: context.conversationId)
            } else {
                modelText = output.text
            }
            if let writeExecution = output.writeExecution {
                writes?.recordDirectWriteResult(writeExecution, in: context.conversationId)
            }

            calls.recordResult(
                ToolResultRecord(toolName: toolName, text: modelText),
                citations: output.citations,
                in: context.conversationId)
            return ToolResult.text(modelText)
        }
    }

    private static func toolCallText(toolName: String, arguments: [String: String]) -> String {
        let nonEmpty = arguments
            .filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
        if nonEmpty.isEmpty { return toolName }
        return "\(toolName) (\(nonEmpty.joined(separator: ", ")))"
    }
}

/// Which Turn each kit conversation's calls belong to, and the tool results and citations each Turn gathered, so the
/// runner can put them on the reply when the Turn ends.
final class ToolCalls: Sendable {
    private struct State {
        var turns: [ConversationID: SourceEntryID] = [:]
        /// The Items each conversation's current Turn has read so far, by Item ID.
        var items: [ConversationID: [SourceEntryID: ItemPayload]] = [:]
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
            $0.items[conversation] = [:]
            $0.results[conversation] = []
            $0.citations[conversation] = []
        }
    }

    func context(for conversation: ConversationID) -> ToolContext? {
        state.withLock { state in
            state.turns[conversation].map { ToolContext(turn: $0, items: state.items[conversation] ?? [:]) }
        }
    }

    /// Records Items a tool call in `conversation`'s current Turn brought in, for later calls' ``ToolContext``.
    func recordItems(_ items: [(id: SourceEntryID, payload: ItemPayload)], in conversation: ConversationID) {
        state.withLock {
            for item in items { $0.items[conversation, default: [:]][item.id] = item.payload }
        }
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
