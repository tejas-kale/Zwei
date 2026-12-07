import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain
import ZweiSource

/// Records one ``ActivityCall`` per Gemini, Routing and connector call (with zero content) into ``ActivityStore``,
/// and notifies ``SpendMonitor`` to check the 80% Budget warning threshold.
final class ActivityRecorder: Sendable {
    struct Purpose: Sendable {
        var source: CallSource
        var reference: CallReference?
    }

    private struct State {
        var purposes: [ConversationID: Purpose] = [:]
        var requestStarts: [ConversationID: ContinuousClock.Instant] = [:]
    }

    private let store: ActivityStore
    private let spendMonitor: SpendMonitor
    private let clock: @Sendable () -> Date
    private let state = Mutex(State())

    init(
        store: ActivityStore,
        spendMonitor: SpendMonitor,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.spendMonitor = spendMonitor
        self.clock = clock
    }

    /// Declares which source and Turn/Run the next model calls in `conversation` belong to.
    func expect(_ conversation: ConversationID, source: CallSource, reference: CallReference?) {
        state.withLock { $0.purposes[conversation] = Purpose(source: source, reference: reference) }
    }

    /// PiDurableKit extension hooking `beforeRequest` (for latency) and `afterResponse` (for tokens, cost and outcome).
    var `extension`: Extension {
        Extension("zwei-activity") {
            Hook.beforeRequest { [self] _, context in
                markRequestStart(in: context.conversationId)
                return nil
            }
            Hook.afterResponse { [self] message, context in
                recordModelResponse(message, in: context.conversationId)
            }
        }
    }

    func markRequestStart(in conversation: ConversationID) {
        state.withLock { $0.requestStarts[conversation] = .now }
    }

    /// Records a Decision-1 Routing call (outside the kit).
    func recordRoutingCall(turn: SourceEntryID, latencyMs: Int, outcome: CallOutcome) {
        let call = ActivityCall(
            startedAt: clock(),
            device: store.device,
            kind: .routing,
            source: .routing,
            reference: .turn(turn),
            estimatedCostUSD: 0,
            latencyMs: latencyMs,
            outcome: outcome
        )
        _ = try? store.record(call)
    }

    /// Records a connector call (tool execution or Watch poll), without any arguments or content.
    func recordConnectorCall(
        service: String,
        operation: String,
        source: CallSource = .chat,
        reference: CallReference?,
        quotaCost: Int? = nil,
        latencyMs: Int,
        outcome: CallOutcome
    ) {
        let call = ActivityCall(
            startedAt: clock(),
            device: store.device,
            kind: .connector(service: service, operation: operation),
            source: source,
            reference: reference,
            quotaCost: quotaCost,
            estimatedCostUSD: 0,
            latencyMs: latencyMs,
            outcome: outcome
        )
        _ = try? store.record(call)
    }

    /// Maps a connector tool's name to its service identifier, or `nil` for local tools (like Reader memory tools).
    static func connectorService(for toolName: String) -> String? {
        if toolName.hasPrefix("gmail_") { return "gmail" }
        if toolName.hasPrefix("calendar_") { return "calendar" }
        if toolName.hasPrefix("reminders_") { return "reminders" }
        if toolName.hasPrefix("github_") { return "github" }
        if toolName.hasPrefix("x_") || toolName.contains("_x_") { return "x" }
        if toolName == GeminiSearch.toolName { return "google_search" }
        if toolName == WebPageReader.toolName { return "web" }
        return nil
    }

    /// Converts a raw error string into a short, content-free failure category for Activity.
    static func sanitizedFailureReason(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "error" }
        switch GeminiErrorClassifier.classify(raw) {
        case .quotaExhausted: return "quota_exhausted"
        case .rateLimited: return "rate_limited"
        case .permanent: return "client_error"
        case .transient:
            let lower = raw.lowercased()
            if lower.contains("timeout") || lower.contains("timed out") { return "timeout" }
            if lower.contains("503") || lower.contains("500") || lower.contains("502") || lower.contains("504") {
                return "server_error"
            }
            return "failed"
        }
    }

    func recordModelResponse(
        _ message: AssistantMessage,
        usageOverride: ScriptedUsage? = nil,
        in conversation: ConversationID
    ) {
        let (purpose, startedAt) = state.withLock { state -> (Purpose, ContinuousClock.Instant?) in
            let p = state.purposes[conversation] ?? Purpose(source: .chat, reference: nil)
            let start = state.requestStarts.removeValue(forKey: conversation)
            return (p, start)
        }
        let latencyMs: Int =
            if let startedAt {
                Self.elapsedMs(since: startedAt)
            } else {
                0
            }
        let brain = Brain(modelID: message.model) ?? .hydrogen
        let input = usageOverride?.input ?? message.usage.input
        let output = usageOverride?.output ?? message.usage.output
        let cached = usageOverride?.cached ?? message.usage.cacheRead
        let cost = GeminiPricing.estimateCostUSD(
            brain: brain, inputTokens: input, outputTokens: output, cachedTokens: cached)

        let outcome: CallOutcome =
            switch message.stopReason {
            case .error: .failed(reason: Self.sanitizedFailureReason(message.errorMessage))
            case .aborted: .failed(reason: "stopped")
            default: .succeeded
            }

        let call = ActivityCall(
            startedAt: clock(),
            device: store.device,
            kind: .model(brain),
            source: purpose.source,
            reference: purpose.reference,
            inputTokens: input > 0 ? input : nil,
            outputTokens: output > 0 ? output : nil,
            cachedTokens: cached > 0 ? cached : nil,
            estimatedCostUSD: cost,
            latencyMs: latencyMs,
            outcome: outcome
        )
        _ = try? store.record(call)

        if !outcome.isFailure {
            spendMonitor.recordGeminiSuccess()
        }
        spendMonitor.checkBudgetAfterCall()
    }

    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return max(0, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }
}
