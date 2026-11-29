import Foundation
import PiDurableKit
import ZweiDomain

/// Context limits and conservative token estimation for email summarisation.
public enum EmailSummaryLimits {
    /// On-device Foundation Models context window on OS 27.
    public static let onDeviceContextWindow = 8_192
    /// Tokens reserved for the generated summary output on-device.
    public static let onDeviceOutputReserve = 512
    /// Maximum estimated input tokens allowed before marking an email too long for on-device context.
    public static let onDeviceMaxInputTokens = onDeviceContextWindow - onDeviceOutputReserve

    /// Conservative token estimate (~4 UTF-8 bytes per token) used for pre-flight context checks.
    public static func estimatedTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return (text.utf8.count + 3) / 4
    }
}

extension ChatEngine {
    /// Summarises a single email on the requested Apple model (`.onDevice` or `.privateCloudCompute`).
    ///
    /// - Never calls OpenRouter or falls back to any other provider.
    /// - Never silently truncates the email; emails exceeding on-device context return `.tooLongForContext`.
    /// - Records every model call in the audit log with `kind: .summarise`, `tier: .p2`, and zero content.
    public func summariseEmail(_ email: GmailMessage, on target: SummaryTarget) async -> EmailSummaryResult {
        let model = target.model
        let prompt = Self.summaryPrompt(for: email)
        let estimatedTokens = EmailSummaryLimits.estimatedTokens(for: prompt)
        let started = ContinuousClock.now

        if target == .onDevice, estimatedTokens > EmailSummaryLimits.onDeviceMaxInputTokens {
            return EmailSummaryResult(
                target: target,
                model: model,
                status: .tooLongForContext,
                durationMs: Self.elapsedMilliseconds(since: started),
                estimatedInputTokens: estimatedTokens
            )
        }

        if target == .privateCloudCompute, case .byTier(.missingEntitlement) = configuration.routing {
            return EmailSummaryResult(
                target: target,
                model: model,
                status: .failed("Private Cloud Compute is unavailable without Apple's entitlement."),
                durationMs: Self.elapsedMilliseconds(since: started),
                estimatedInputTokens: estimatedTokens
            )
        }

        do {
            let agent = AgentChange(model: ModelRef(provider: ProviderID(model.provider), modelId: model.model))
            let conversation = try await harness.createConversation(agent: agent)
            recorder.expect(conversation.id, tier: .p2, kind: .summarise)
            let events = try await harness.watchEvents(conversation.id)
            let submission = try await conversation.submit(prompt, whenBusy: .reject)
            let outcome = await Self.drive(
                submission, events: events, harness: harness, timeout: configuration.callTimeout
            ) { _ in }
            let elapsedMs = Self.elapsedMilliseconds(since: started)

            let status: EmailSummaryStatus
            switch outcome {
            case .answered(let text, _):
                status = .summarised(text)
            case .timedOut:
                Task { try? await conversation.abort() }
                status = .failed("The model took too long to answer")
            case .refused(let failure):
                status = .failed(failure.message)
            case .failed(let detail):
                status = Self.isContextOverflow(detail) ? .tooLongForContext : .failed(detail)
            }

            return EmailSummaryResult(
                target: target,
                model: model,
                status: status,
                durationMs: elapsedMs,
                estimatedInputTokens: estimatedTokens
            )
        } catch {
            let detail = String(describing: error)
            let status: EmailSummaryStatus = Self.isContextOverflow(detail) ? .tooLongForContext : .failed(detail)
            return EmailSummaryResult(
                target: target,
                model: model,
                status: status,
                durationMs: Self.elapsedMilliseconds(since: started),
                estimatedInputTokens: estimatedTokens
            )
        }
    }

    /// Summarises an email on both `.onDevice` and `.privateCloudCompute` for side-by-side comparison.
    public func compareEmailSummaries(for email: GmailMessage) async -> EmailSummaryComparison {
        let onDevice = await summariseEmail(email, on: .onDevice)
        let pcc = await summariseEmail(email, on: .privateCloudCompute)
        return EmailSummaryComparison(onDevice: onDevice, privateCloudCompute: pcc)
    }

    /// Builds the full summarisation prompt without truncating any part of the email.
    static func summaryPrompt(for email: GmailMessage) -> String {
        """
        Summarise this email concisely in plain language. Include key facts, dates, decisions, and any action items. Do not invent details.

        From: \(email.sender)
        Date: \(email.date)
        Subject: \(email.subject)

        \(email.body)
        """
    }

    private static func isContextOverflow(_ detail: String) -> Bool {
        detail.localizedCaseInsensitiveContains("exceeds the context window")
            || detail.localizedCaseInsensitiveContains("context window")
            || detail.localizedCaseInsensitiveContains("context length")
    }

    private static func elapsedMilliseconds(since started: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - started
        let secondsMs = Int(elapsed.components.seconds) * 1_000
        let attosecondsMs = Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        return max(0, secondsMs + attosecondsMs)
    }
}
