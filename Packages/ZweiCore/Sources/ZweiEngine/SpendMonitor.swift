import Foundation
import Synchronization
import ZweiDomain
import ZweiSource

/// Watches estimated monthly Spend against the user's Budget and AI Studio stop errors (402 / persistent 429).
///
/// - At 80% of the Budget, writes at most one Post per calendar month (belonging to no Workflow).
/// - When AI Studio stops calls (402 or persistent 429), writes one Post to "Needs you" until calls succeed again.
/// - Never pauses, steps down or refuses work for spending.
public final class SpendMonitor: Sendable {
    private let source: SourceStore
    private let activity: ActivityStore?
    private let budgetProvider: (@Sendable () -> Double?)?
    private let clock: @Sendable () -> Date
    private let calendar: Calendar
    private let spendCapNoticePosted = Mutex(false)

    public init(
        source: SourceStore,
        activity: ActivityStore?,
        budgetProvider: (@Sendable () -> Double?)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current
    ) {
        self.source = source
        self.activity = activity
        self.budgetProvider = budgetProvider
        self.clock = clock
        self.calendar = calendar
    }

    /// Checks whether this month's estimated Spend has reached 80% of the Budget, posting at most one notice per month.
    /// Never blocks, pauses or refuses work.
    public func checkBudgetAfterCall(at date: Date? = nil) {
        guard let activity,
            let budget = budgetProvider?(),
            budget > 0
        else { return }

        let now = date ?? clock()
        let month = YearMonth.from(now, calendar: calendar)
        let localKey = "spend.budgetWarning.\(month.key)"
        if (try? activity.localValue(for: localKey)) != nil {
            return
        }

        guard let summary = try? activity.spendSummary(for: month, budgetUSD: budget),
            summary.isAtOrAboveWarningThreshold
        else { return }

        // Also check synced Source entries so two devices do not post duplicate warnings for the same month.
        if hasBudgetWarningPost(for: month.key) {
            try? activity.setLocalValue(Data([1]), for: localKey)
            return
        }

        let spent = SpendFormatter.estimatedUSD(summary.totalEstimatedUSD)
        let budgetText = SpendFormatter.budgetUSD(budget)
        let text =
            "Estimated Gemini spend this month has reached \(spent) (80% of your \(budgetText) budget). Zwei will keep working as normal."
        _ = try? source.append(
            NewEntry(
                kind: .post,
                text: text,
                post: PostPayload(
                    workflowID: nil,
                    workflowName: nil,
                    noticeKind: .budgetWarning,
                    monthKey: month.key,
                    isFailure: false,
                    needsAttention: true
                )
            ))
        try? activity.setLocalValue(Data([1]), for: localKey)
    }

    /// Clears the active AI Studio stop notice flag once a Gemini call succeeds again.
    public func recordGeminiSuccess() {
        spendCapNoticePosted.withLock { $0 = false }
    }

    /// Writes one self-notice Post to "Needs you" when AI Studio stops calls (HTTP 402 or persistent 429).
    public func recordAIStudioStop(detail: String, kind: GeminiErrorKind) {
        guard kind == .quotaExhausted || kind == .rateLimited else { return }
        let shouldPost = spendCapNoticePosted.withLock { posted -> Bool in
            if posted { return false }
            posted = true
            return true
        }
        guard shouldPost else { return }

        let reasonText =
            switch kind {
            case .quotaExhausted:
                "AI Studio stopped Gemini calls (spend cap or quota reached)."
            case .rateLimited:
                "AI Studio stopped Gemini calls (rate limit persisted after backoff)."
            case .transient, .permanent:
                "AI Studio stopped Gemini calls."
            }
        let text = "\(reasonText) Check your AI Studio billing and limits, then retry your message."
        _ = try? source.append(
            NewEntry(
                kind: .post,
                text: text,
                post: PostPayload(
                    workflowID: nil,
                    workflowName: nil,
                    noticeKind: .spendCapReached,
                    monthKey: nil,
                    isFailure: false,
                    needsAttention: true
                )
            ))
    }

    private func hasBudgetWarningPost(for monthKey: String) -> Bool {
        guard let recent = try? source.newest(200) else { return false }
        return recent.contains { entry in
            entry.kind == .post
                && entry.post?.noticeKind == .budgetWarning
                && entry.post?.monthKey == monthKey
        }
    }
}
