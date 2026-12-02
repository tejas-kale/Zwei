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
    private let availabilityLock = Mutex(())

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

    /// Hard-stop periods persist in Source so reopened and synced runners also leave those due times missed.
    /// An active stop ends at `.distantFuture` until a Gemini call succeeds.
    public var aiStudioStopIntervals: [DateInterval] {
        let entries = (try? source.entries(ofKinds: [.aiStudioStopped, .aiStudioResumed])) ?? []
        var intervals: [DateInterval] = []
        var start: Date?
        for entry in entries {
            if entry.kind == .aiStudioStopped {
                if start == nil { start = entry.writtenAt }
            } else if let stoppedAt = start {
                intervals.append(DateInterval(start: stoppedAt, end: max(stoppedAt, entry.writtenAt)))
                start = nil
            }
        }
        if let start { intervals.append(DateInterval(start: start, end: .distantFuture)) }
        return intervals
    }

    public var isAIStudioStopped: Bool { aiStudioStopIntervals.last?.end == .distantFuture }

    /// Records recovery once, retaining the preceding stop period so its Runs are never caught up.
    public func recordGeminiSuccess() {
        availabilityLock.withLock { _ in
            guard isAIStudioStopped else { return }
            _ = try? source.append(NewEntry(kind: .aiStudioResumed, text: ""))
        }
    }

    /// Writes one self-notice Post to "Needs you" when AI Studio stops calls (HTTP 402 or persistent 429).
    public func recordAIStudioStop(detail: String, kind: GeminiErrorKind) {
        guard kind == .quotaExhausted || kind == .rateLimited else { return }
        let shouldPost = availabilityLock.withLock { _ -> Bool in
            guard !isAIStudioStopped else { return false }
            return (try? source.append(NewEntry(kind: .aiStudioStopped, text: ""))) != nil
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
