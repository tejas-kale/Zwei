import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

/// Records every model response the kit receives in the audit log.
///
/// It hooks the kit's `afterResponse`, which runs once per model call (answers, errors and, later, each tool-use
/// round), so no call can skip the log. The engine says beforehand what each kit conversation's calls are for
/// (``expect(_:tier:kind:)``); the hook reads only the response's provider, model, usage and stop reason, never its
/// content.
final class AuditRecorder: Sendable {
    private let log: any AuditLog
    private let gate: ZeroRetentionGate
    private let purposes = Mutex<[ConversationID: Purpose]>([:])

    struct Purpose: Sendable {
        var tier: Tier
        var kind: ModelCallKind
    }

    init(log: any AuditLog, gate: ZeroRetentionGate) {
        self.log = log
        self.gate = gate
    }

    /// Declares the tier and kind of the next calls in `conversation`.
    func expect(_ conversation: ConversationID, tier: Tier, kind: ModelCallKind) {
        purposes.withLock { $0[conversation] = Purpose(tier: tier, kind: kind) }
    }

    var `extension`: Extension {
        Extension("zwei-audit") {
            Hook.afterResponse { [self] message, context in
                try await record(message, in: context.conversationId)
            }
        }
    }

    /// Records a classifier call. The classifier runs outside the kit, so it reports its calls itself: no text and
    /// no token counts. Its tier is the label it gave, or P2 when it failed (as the draft fails closed).
    func record(_ call: ClassifierCall) async {
        let tier: Tier
        let succeeded: Bool
        switch call.outcome {
        case .labelled(let result): (tier, succeeded) = (result.tier, true)
        case .failed: (tier, succeeded) = (.p2, false)
        }
        try? await log.append(
            AuditRecord(
                time: call.startedAt, tier: tier, kind: .classify, model: call.model,
                zeroRetention: gate.zeroRetention(call.model), tokensIn: 0, tokensOut: 0, succeeded: succeeded))
    }

    private func record(_ message: AssistantMessage, in conversation: ConversationID) async throws {
        // A call with no declared purpose is treated as the most private, so the log never understates a tier.
        let purpose = purposes.withLock { $0[conversation] } ?? Purpose(tier: .p2, kind: .chat)
        let model = ModelID(provider: message.provider.rawValue, model: message.model)
        let zeroRetention = gate.zeroRetention(model)
        try await log.append(
            AuditRecord(
                time: Date(), tier: purpose.tier, kind: purpose.kind, model: model, zeroRetention: zeroRetention,
                tokensIn: message.usage.input + message.usage.cacheRead + message.usage.cacheWrite, tokensOut: message.usage.output,
                succeeded: message.stopReason != .error && message.stopReason != .aborted))
    }
}
