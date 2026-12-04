import Foundation
import Testing
import ZweiDomain

@Suite struct SpendAndActivityTests {
    @Test func pricingComputesTokensTimesListPrices() {
        // Hydrogen: $0.50 / 1M input, $0.125 / 1M cached, $3.00 / 1M output.
        let hydrogenCost = GeminiPricing.estimateCostUSD(
            brain: .hydrogen, inputTokens: 1_000_000, outputTokens: 500_000, cachedTokens: 200_000)
        #expect(abs(hydrogenCost - (0.50 + 0.025 + 1.50)) < 0.000001)

        // Lite: $0.10 / 1M input, $0.025 / 1M cached, $0.40 / 1M output.
        let liteCost = GeminiPricing.estimateCostUSD(brain: .lite, inputTokens: 500_000, outputTokens: 250_000)
        #expect(abs(liteCost - (0.05 + 0.10)) < 0.000001)

        // Neon: $1.25 / 1M input, $0.3125 / 1M cached, $10.00 / 1M output.
        let neonCost = GeminiPricing.estimateCostUSD(brain: .neon, inputTokens: 100_000, outputTokens: 100_000)
        #expect(abs(neonCost - (0.125 + 1.00)) < 0.000001)
    }

    @Test func spendAmountsUsePlainCurrencyWhenTheViewLabelsTheEstimate() {
        #expect(SpendFormatter.estimatedUSD(0) == "$0.00")
        #expect(SpendFormatter.estimatedUSD(0.00001) == "<$0.0001")
        #expect(SpendFormatter.estimatedUSD(0.0042) == "$0.0042")
        #expect(SpendFormatter.estimatedUSD(12.34) == "$12.34")
    }

    @Test func spendSummaryWarningThresholdAtEightyPercent() {
        let month = YearMonth(year: 2026, month: 12)
        let below = SpendSummary(
            month: month, budgetUSD: 50, totalEstimatedUSD: 39.99, byCategory: [:], byBrain: [:],
            routingEstimatedUSD: 0)
        #expect(!below.isAtOrAboveWarningThreshold)

        let atThreshold = SpendSummary(
            month: month, budgetUSD: 50, totalEstimatedUSD: 40.0, byCategory: [:], byBrain: [:],
            routingEstimatedUSD: 0)
        #expect(atThreshold.isAtOrAboveWarningThreshold)
        #expect(atThreshold.fractionOfBudget == 0.8)

        let noBudget = SpendSummary(
            month: month, budgetUSD: nil, totalEstimatedUSD: 100.0, byCategory: [:], byBrain: [:],
            routingEstimatedUSD: 0)
        #expect(!noBudget.isAtOrAboveWarningThreshold)
    }

    @Test func activityFilterMatchesBrainConnectorWorkflowFailuresAndTurn() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let device = DeviceID("mac")
        let turn1 = EntryID()
        let turn2 = EntryID()

        let geminiCall = ActivityCall(
            startedAt: now, device: device, kind: .gemini(brain: .neon), source: .chat,
            reference: .turn(turn1), inputTokens: 100, outputTokens: 50, estimatedCostUSD: 0.001, latencyMs: 420,
            outcome: .succeeded)
        let connectorCall = ActivityCall(
            startedAt: now, device: device, kind: .connector(service: "gmail", operation: "gmail_search"),
            source: .chat, reference: .turn(turn1), latencyMs: 180, outcome: .succeeded)
        let workflowFailure = ActivityCall(
            startedAt: now, device: device, kind: .gemini(brain: .lite),
            source: .workflow(id: "wf-morning", name: "Morning brief"),
            reference: .run("run-1"), latencyMs: 90, outcome: .failed(reason: "429"))
        let otherTurn = ActivityCall(
            startedAt: now, device: device, kind: .gemini(brain: .hydrogen), source: .chat,
            reference: .turn(turn2), latencyMs: 250, outcome: .succeeded)

        let all = [geminiCall, connectorCall, workflowFailure, otherTurn]
        #expect(all.filter { ActivityFilter(brain: .neon).matches($0) } == [geminiCall])
        #expect(all.filter { ActivityFilter(connector: "gmail").matches($0) } == [connectorCall])
        #expect(all.filter { ActivityFilter(workflowID: "wf-morning").matches($0) } == [workflowFailure])
        #expect(all.filter { ActivityFilter(failuresOnly: true).matches($0) } == [workflowFailure])
        #expect(all.filter { ActivityFilter(turnID: turn1).matches($0) } == [geminiCall, connectorCall])
        #expect(all.filter { ActivityFilter(runID: "run-1").matches($0) } == [workflowFailure])
    }

    @Test func privateCallsFilterOnTheirOwnAndTotalInAPrivateBucketAtZeroCost() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let device = DeviceID("mac")
        let privateCall = ActivityCall(
            startedAt: now, device: device, kind: .gemini(brain: .private), source: .chat,
            reference: .turn(EntryID()), inputTokens: 1_200, outputTokens: 300, estimatedCostUSD: 0, latencyMs: 2_400,
            outcome: .succeeded)
        let geminiCall = ActivityCall(
            startedAt: now, device: device, kind: .gemini(brain: .hydrogen), source: .chat,
            reference: .turn(EntryID()), inputTokens: 100, outputTokens: 50, estimatedCostUSD: 0.001, latencyMs: 420,
            outcome: .succeeded)

        #expect([privateCall, geminiCall].filter { ActivityFilter(brain: .private).matches($0) } == [privateCall])
        #expect(privateCall.modelBucket == .private)
        #expect(ModelBucket.private.brain == .private)
        #expect(ModelBucket.private.displayName == "Private")
        #expect(privateCall.kind.displayTitle == "Private")
    }

    @Test func selfNoticePostAppearsInChatTimeline() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let post = SourceEntry(
            kind: .post,
            writtenAt: now,
            device: DeviceID("mac"),
            text: "Estimated monthly spend has reached 80% of your budget.",
            post: PostPayload(noticeKind: .budgetWarning, monthKey: "2026-12")
        )
        let encoded = try JSONEncoder().encode(post)
        let decoded = try JSONDecoder().decode(SourceEntry.self, from: encoded)
        #expect(decoded == post)
        #expect(decoded.post?.isSelfNotice == true)
        #expect(decoded.post?.workflowID == nil)

        let timeline = ChatTimeline([decoded])
        #expect(timeline.entries == [decoded])
    }
}
