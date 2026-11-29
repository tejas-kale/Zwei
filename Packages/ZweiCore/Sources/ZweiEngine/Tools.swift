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
///
/// Every tool declares the tier of what it returns: Gmail's tools P2, X's public search and user posts P0, X
/// bookmarks and lists P1. A result taints its chat to that tier the moment it arrives, before any model sees it.
public struct ChatTool: Sendable {
    public var name: String
    public var description: String
    /// The tool's arguments, all strings, by name, with a description of each for the model. All required.
    public var parameters: [String: String]
    /// The tier of what the tool returns.
    public var outputTier: Tier
    /// Runs the tool with its arguments and request context. Its result goes to the model as text; throwing gives
    /// the model an error result.
    public var execute: @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput

    public init(
        name: String, description: String, parameters: [String: String] = [:], outputTier: Tier,
        run: @escaping @Sendable (_ arguments: [String: String]) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.outputTier = outputTier
        self.execute = { arguments, _ in ChatToolOutput(text: try await run(arguments)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:], outputTier: Tier,
        execute: @escaping @Sendable (_ arguments: [String: String]) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.outputTier = outputTier
        self.execute = { arguments, _ in try await execute(arguments) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:], outputTier: Tier,
        execute: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.outputTier = outputTier
        self.execute = { arguments, context in ChatToolOutput(text: try await execute(arguments, context)) }
    }

    /// The kit tool: it runs ``execute`` and taints the chat before the result is recorded. When the result makes the
    /// chat too private for the model of the call in progress, the result is withheld and the run ends there, so the
    /// engine can route the reply again at the chat's new tier.
    func kitTool(guard callGuard: CallGuard) -> Tool {
        let properties = JSONObject(
            uniqueKeysWithValues: parameters.map { ($0.key, JSONValue.object(JSONSchema.string($0.value).json)) })
        var schema: JSONObject = ["type": "object", "properties": .object(properties)]
        if !parameters.isEmpty { schema["required"] = .array(parameters.keys.sorted().map(JSONValue.string)) }
        let execute = execute
        let tier = outputTier
        let toolName = name
        return Tool(name, description: description, parameters: JSONSchema(schema), replay: .safe) {
            (arguments: [String: String], context: ToolCallContext) async throws -> ToolResult in
            let toolContext =
                callGuard.context(for: context.conversationId)
                ?? ToolContext(requestID: MessageID(), chatID: ChatID())
            await callGuard.notifyToolCalled(in: context.conversationId, name: toolName, tier: tier)
            let output = try await execute(arguments, toolContext)
            guard await callGuard.taint(context.conversationId, to: tier) else {
                return ToolResult.text(CallGuard.refusal).terminating()
            }
            callGuard.recordResult(
                ToolResultRecord(toolName: toolName, text: output.text, tier: tier),
                citations: output.citations,
                in: context.conversationId)
            return ToolResult.text(output.text)
        }
    }
}

/// Which model each kit conversation's calls go to, so a tool result that taints a chat mid-call cannot reach a
/// model the chat may no longer use (an unapproved OpenRouter model, once the chat is P2).
///
/// The engine declares each call (its chat, request, model and whether the user approved it) and mirrors every chat's
/// tier here.
final class CallGuard: Sendable {
    /// What a withheld tool result says, and the failure the cut-off call ends with.
    static let refusal = "Withheld: this result is P2, and the model of this call may not see P2 text"

    private struct Call {
        var chat: ChatID
        var requestID: MessageID
        var model: ModelID
        var approved: Bool
    }

    private struct State {
        var calls: [ConversationID: Call] = [:]
        var tiers: [ChatID: Tier] = [:]
        var cutOff: Set<ConversationID> = []
        var results: [ConversationID: [ToolResultRecord]] = [:]
        var citations: [ConversationID: [EmailCitation]] = [:]
    }

    private let state = Mutex(State())
    /// Tells the engine a tool result raised a chat's tier, so it stores and announces it.
    private let onTaint = Mutex<(@Sendable (ChatID, Tier) async -> Void)?>(nil)
    /// Tells the engine a tool was called in a chat, so it can emit `ChatEvent.toolCalled`.
    private let onToolCalled = Mutex<(@Sendable (ChatID, String, Tier) async -> Void)?>(nil)

    func setOnTaint(_ handler: @escaping @Sendable (ChatID, Tier) async -> Void) {
        onTaint.withLock { $0 = handler }
    }

    func setOnToolCalled(_ handler: @escaping @Sendable (ChatID, String, Tier) async -> Void) {
        onToolCalled.withLock { $0 = handler }
    }

    func notifyToolCalled(in conversation: ConversationID, name: String, tier: Tier) async {
        let chat = state.withLock { $0.calls[conversation]?.chat }
        if let chat { await onToolCalled.withLock({ $0 })?(chat, name, tier) }
    }

    /// Declares the next calls in `conversation`.
    func expect(_ conversation: ConversationID, chat: ChatID, requestID: MessageID, model: ModelID, approved: Bool) {
        state.withLock {
            $0.calls[conversation] = Call(chat: chat, requestID: requestID, model: model, approved: approved)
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

    /// Records a permitted tool result and any citations produced during `conversation`'s current call.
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

    /// Mirrors a chat's tier. It only rises.
    func raise(_ chat: ChatID, to tier: Tier) {
        state.withLock { $0.tiers[chat] = max($0.tiers[chat] ?? .p0, tier) }
    }

    /// Whether a chat of `tier` may send text to `model`: never P2 to OpenRouter without the user's approval.
    static func permits(_ model: ModelID, tier: Tier, approved: Bool) -> Bool {
        tier < .p2 || approved || !ZeroRetentionGate.isOpenRouter(model.provider)
    }

    /// A tool result of `tier` arrived in `conversation`: raises its chat's tier and tells the engine. Returns whether
    /// the call may go on; when it may not, the conversation is marked cut off.
    func taint(_ conversation: ConversationID, to tier: Tier) async -> Bool {
        let (chat, permitted) = state.withLock { state -> (ChatID?, Bool) in
            // A call the engine did not declare counts as unapproved, to OpenRouter.
            guard let call = state.calls[conversation] else {
                state.cutOff.insert(conversation)
                return (nil, false)
            }
            state.tiers[call.chat] = max(state.tiers[call.chat] ?? .p0, tier)
            // A newly fetched P2 tool result was never shown in any prior approval card, so even an approved
            // OpenRouter call must not receive it.
            let newlyFetchedP2OnOpenRouter =
                tier >= .p2 && ZeroRetentionGate.isOpenRouter(call.model.provider)
            let permitted =
                !newlyFetchedP2OnOpenRouter
                && Self.permits(call.model, tier: state.tiers[call.chat]!, approved: call.approved)
            if !permitted { state.cutOff.insert(conversation) }
            return (call.chat, permitted)
        }
        if let chat { await onTaint.withLock({ $0 })?(chat, tier) }
        return permitted
    }

    /// Whether `conversation`'s call was cut off by a tool result; clears the mark.
    func takeCutOff(_ conversation: ConversationID) -> Bool {
        state.withLock { $0.cutOff.remove(conversation) != nil }
    }
}
