import Foundation
import Testing
import ZweiDomain
import ZweiSource

@Suite struct ActivityStoreTests {
    private static let utc: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Self.utc.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    @Test func recordsCallsAndComputesSpendSummaryByCategoryAndBrain() throws {
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), calendar: Self.utc)
        let turnID = EntryID()
        let day = date(2026, 12, 2)

        let chatCall = ActivityCall(
            startedAt: day, device: DeviceID("mac"), kind: .gemini(brain: .hydrogen), source: .chat,
            reference: .turn(turnID), inputTokens: 1_000_000, outputTokens: 100_000,
            estimatedCostUSD: 0.80, latencyMs: 650, outcome: .succeeded)
        let workflowCall = ActivityCall(
            startedAt: day.addingTimeInterval(60), device: DeviceID("mac"), kind: .gemini(brain: .lite),
            source: .workflow(id: "wf-1", name: "Morning brief"), reference: .run("run-1"),
            inputTokens: 500_000, outputTokens: 100_000, estimatedCostUSD: 0.09, latencyMs: 320, outcome: .succeeded)
        let writerCall = ActivityCall(
            startedAt: day.addingTimeInterval(120), device: DeviceID("mac"), kind: .gemini(brain: .hydrogen),
            source: .writer, inputTokens: 200_000, outputTokens: 50_000, estimatedCostUSD: 0.25, latencyMs: 900,
            outcome: .succeeded)
        let routingCall = ActivityCall(
            startedAt: day.addingTimeInterval(180), device: DeviceID("mac"), kind: .routing, source: .routing,
            reference: .turn(turnID), inputTokens: 1_000, outputTokens: 10, estimatedCostUSD: 0.01, latencyMs: 85,
            outcome: .succeeded)
        let connectorCall = ActivityCall(
            startedAt: day.addingTimeInterval(240), device: DeviceID("mac"),
            kind: .connector(service: "gmail", operation: "gmail_search"), source: .chat,
            reference: .turn(turnID), quotaCost: nil, estimatedCostUSD: 0, latencyMs: 140, outcome: .succeeded)

        #expect(try store.record(chatCall) == true)
        #expect(try store.record(chatCall) == false)  // Idempotent: never double-counts.
        try store.record(workflowCall)
        try store.record(writerCall)
        try store.record(routingCall)
        try store.record(connectorCall)

        let summary = try store.spendSummary(for: YearMonth(year: 2026, month: 12), budgetUSD: 50)
        #expect(abs(summary.totalEstimatedUSD - 1.15) < 0.0001)
        #expect(abs((summary.byCategory[.chat] ?? 0) - 0.80) < 0.0001)
        #expect(abs((summary.byCategory[.workflows] ?? 0) - 0.09) < 0.0001)
        #expect(abs((summary.byCategory[.writer] ?? 0) - 0.25) < 0.0001)
        #expect(abs((summary.byCategory[.routing] ?? 0) - 0.01) < 0.0001)
        #expect(abs((summary.byBrain[.hydrogen] ?? 0) - 1.05) < 0.0001)
        #expect(abs((summary.byBrain[.lite] ?? 0) - 0.09) < 0.0001)
        #expect(abs((summary.byBrain[.neon] ?? 0) - 0.0) < 0.0001)
        #expect(abs(summary.routingEstimatedUSD - 0.01) < 0.0001)

        // "Show calls" for a Turn returns only that Turn's calls, oldest first.
        let turnCalls = try store.calls(forTurn: turnID)
        #expect(turnCalls.map(\.id) == [chatCall.id, routingCall.id, connectorCall.id])
    }

    @Test func spendSplitByBrainListsPrivateWithItsTokensAtZero() throws {
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), calendar: Self.utc)
        let month = YearMonth(year: 2026, month: 12)

        let empty = try store.spendSummary(for: month, budgetUSD: 50)
        #expect(empty.byBrain[.private] == 0)
        #expect(empty.tokensByBrain[.private] == 0)

        for (offset, tokens) in [(0, (1_200, 300)), (60, (800, 200))] {
            try store.record(ActivityCall(
                startedAt: date(2026, 12, 2).addingTimeInterval(TimeInterval(offset)), device: DeviceID("mac"),
                kind: .gemini(brain: .private), source: .chat, reference: .turn(EntryID()),
                inputTokens: tokens.0, outputTokens: tokens.1, estimatedCostUSD: 0, latencyMs: 2_000,
                outcome: .succeeded))
        }
        try store.record(ActivityCall(
            startedAt: date(2026, 12, 2), device: DeviceID("mac"), kind: .gemini(brain: .lite), source: .chat,
            inputTokens: 500_000, outputTokens: 100_000, estimatedCostUSD: 0.09, latencyMs: 320, outcome: .succeeded))

        let summary = try store.spendSummary(for: month, budgetUSD: 50)
        #expect(summary.byBrain[.private] == 0)
        #expect(summary.tokensByBrain[.private] == 2_500)
        #expect(summary.tokensByBrain[.lite] == 600_000)
        #expect(abs(summary.totalEstimatedUSD - 0.09) < 0.0001, "Private adds nothing to Spend")
        #expect(abs((summary.byCategory[.chat] ?? 0) - 0.09) < 0.0001)

        // The tokens survive pruning, like any Brain's monthly total.
        try store.pruneCallsOlderThan(days: 90, now: date(2027, 6, 1))
        #expect(try store.spendSummary(for: month, budgetUSD: 50).tokensByBrain[.private] == 2_500)
    }

    @Test func pruningDeletesCallsOlderThan90DaysButKeepsMonthlyPerBrainTotalsForever() throws {
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), calendar: Self.utc)
        let oldDate = date(2026, 1, 10)
        let recentDate = date(2026, 12, 1)
        let now = date(2026, 12, 2)

        let oldCall = ActivityCall(
            startedAt: oldDate, device: DeviceID("mac"), kind: .gemini(brain: .neon), source: .chat,
            inputTokens: 100_000, outputTokens: 50_000, cachedTokens: 10_000, estimatedCostUSD: 0.625,
            latencyMs: 1200, outcome: .succeeded)
        let recentCall = ActivityCall(
            startedAt: recentDate, device: DeviceID("mac"), kind: .gemini(brain: .lite), source: .chat,
            inputTokens: 10_000, outputTokens: 5_000, estimatedCostUSD: 0.003, latencyMs: 150, outcome: .succeeded)

        try store.record(oldCall)
        try store.record(recentCall)

        let deleted = try store.pruneCallsOlderThan(days: 90, now: now)
        #expect(deleted == 1)
        #expect(try store.call(oldCall.id) == nil)
        #expect(try store.call(recentCall.id) != nil)

        // Monthly per-Brain totals survive pruning forever.
        let janTotals = try store.monthlyTotals(for: YearMonth(year: 2026, month: 1))
        #expect(janTotals.count == 1)
        #expect(janTotals[0].bucket == .neon)
        #expect(janTotals[0].callCount == 1)
        #expect(janTotals[0].inputTokens == 100_000)
        #expect(janTotals[0].outputTokens == 50_000)
        #expect(janTotals[0].cachedTokens == 10_000)
        #expect(abs(janTotals[0].estimatedCostUSD - 0.625) < 0.0001)

        // SpendSummary for pruned month still reports historical Brain total.
        let janSummary = try store.spendSummary(for: YearMonth(year: 2026, month: 1), budgetUSD: nil)
        #expect(abs(janSummary.totalEstimatedUSD - 0.625) < 0.0001)
        #expect(abs((janSummary.byBrain[.neon] ?? 0) - 0.625) < 0.0001)
    }

    @Test func replayingPrunedCallDoesNotCountItAgain() throws {
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), calendar: Self.utc)
        let call = ActivityCall(startedAt: date(2026, 1, 10), device: DeviceID("mac"),
            kind: .gemini(brain: .neon), source: .chat, estimatedCostUSD: 1,
            latencyMs: 1, outcome: .succeeded)
        try store.record(call)
        try store.pruneCallsOlderThan(now: date(2026, 12, 2))
        #expect(try store.insert(call) == false)
        #expect(try store.call(call.id) == nil)
        #expect(try store.monthlyTotals(for: YearMonth(year: 2026, month: 1)).first?.estimatedCostUSD == 1)
    }

    @Test func spendSummaryIncludesPrunedCallsFromPartiallyRetainedMonth() throws {
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), calendar: Self.utc)
        for (day, cost) in [(1, 1.0), (25, 2.0)] {
            try store.record(ActivityCall(startedAt: date(2026, 1, day), device: DeviceID("mac"),
                kind: .gemini(brain: .neon), source: .chat, estimatedCostUSD: cost, latencyMs: 1, outcome: .succeeded))
        }
        try store.pruneCallsOlderThan(now: date(2026, 4, 15))
        #expect(try store.spendSummary(for: YearMonth(year: 2026, month: 1), budgetUSD: nil).totalEstimatedUSD == 3)
    }

    @Test func activityPersistsAcrossReopenInSharedSQLiteFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Zwei.sqlite")

        let source = try SourceStore.open(at: file, device: DeviceID("mac"))
        let activity = try ActivityStore.open(at: file, device: DeviceID("mac"), calendar: Self.utc)
        _ = try source.append(.message("Hello"))
        let call = ActivityCall(
            startedAt: date(2026, 12, 2), device: DeviceID("mac"), kind: .gemini(brain: .hydrogen), source: .chat,
            inputTokens: 1_000, outputTokens: 200, estimatedCostUSD: 0.0011, latencyMs: 300, outcome: .succeeded)
        try activity.record(call)
        activity.close()
        source.close()

        let reopened = try ActivityStore.open(at: file, device: DeviceID("mac"), calendar: Self.utc)
        defer { reopened.close() }
        #expect(try reopened.call(call.id) == call)
        #expect(try reopened.monthlyTotals().count == 1)
    }
}
