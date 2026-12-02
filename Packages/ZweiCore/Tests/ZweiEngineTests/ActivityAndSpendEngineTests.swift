import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct ActivityAndSpendEngineTests {
    @Test func recordsOneCallPerGeminiRoutingAndConnectorCallWithNoContent() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let activity = try ActivityStore.open(at: nil, device: EngineHarness.device)
        let router = ScriptedRouter()
        router.script(.hydrogen)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("gmail_search", ["query": "secret subject"]),
            .text("Found your secret email."))
        let gmailTool = ChatTool(
            name: "gmail_search", description: "Search Gmail", parameters: ["query": "Query"]
        ) { _, _ in
            "Found 1 message"
        }

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                router: router,
                retryDelay: .zero,
                tools: [gmailTool],
                activity: activity
            ))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("Find my secret email")
        var settledReply: SourceEntry?
        for _ in 0..<200 {
            let replies = try source.entries(targeting: message.id).filter { $0.kind == .reply }
            if let last = replies.last {
                settledReply = last
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let reply = try #require(settledReply)
        #expect(reply.status == .complete)
        #expect(reply.turn?.estimatedCostUSD != nil)

        let turnCalls = try activity.calls(forTurn: message.id)
        // 1 Routing call + 1st Gemini call (tool call) + 1 Gmail connector call + 2nd Gemini call (final answer) = 4 Calls.
        #expect(turnCalls.count == 4)
        #expect(turnCalls.filter { $0.kind == .routing }.count == 1)
        #expect(turnCalls.filter { $0.kind == .gemini(brain: .hydrogen) }.count == 2)
        #expect(turnCalls.filter { $0.kind == .connector(service: "gmail", operation: "gmail_search") }.count == 1)
        #expect(turnCalls.allSatisfy { $0.outcome == .succeeded })
        #expect(turnCalls.allSatisfy { $0.latencyMs >= 0 })

        // Verify no user or model content leaked into the serialised ActivityCall JSON.
        let encoded = try JSONEncoder().encode(turnCalls)
        let jsonText = String(decoding: encoded, as: UTF8.self)
        #expect(!jsonText.contains("secret subject"))
        #expect(!jsonText.contains("Find my secret email"))
        #expect(!jsonText.contains("Found your secret email"))
    }

    @Test func eightyPercentBudgetMakesOneSelfNoticePostAndNeverStopsWork() async throws {
        let now = Date(timeIntervalSince1970: 1_764_676_800)  // 2026-12-02
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: { now })
        let activity = try ActivityStore.open(at: nil, device: EngineHarness.device, clock: { now })

        // Seed 75% of a $10 budget ($7.50).
        try activity.record(
            ActivityCall(
                startedAt: now, device: EngineHarness.device, kind: .gemini(brain: .neon), source: .chat,
                inputTokens: 1_000_000, outputTokens: 625_000, estimatedCostUSD: 7.50, latencyMs: 500,
                outcome: .succeeded))

        let monitor = SpendMonitor(
            source: source, activity: activity, budgetProvider: { 10.0 }, clock: { now })
        monitor.checkBudgetAfterCall(at: now)

        // Below 80%: no Post yet.
        let postsBefore = try source.newest(50).filter { $0.kind == .post }
        #expect(postsBefore.isEmpty)

        // Push spend to $8.50 (85% of $10 budget) -> triggers ONE Post.
        try activity.record(
            ActivityCall(
                startedAt: now.addingTimeInterval(60), device: EngineHarness.device, kind: .gemini(brain: .neon),
                source: .chat, inputTokens: 200_000, outputTokens: 75_000, estimatedCostUSD: 1.00, latencyMs: 400,
                outcome: .succeeded))
        monitor.checkBudgetAfterCall(at: now)

        // Push spend to $12.00 (120% of $10 budget) -> must NOT make a second Post in the same month.
        try activity.record(
            ActivityCall(
                startedAt: now.addingTimeInterval(120), device: EngineHarness.device, kind: .gemini(brain: .neon),
                source: .chat, inputTokens: 500_000, outputTokens: 287_500, estimatedCostUSD: 3.50, latencyMs: 450,
                outcome: .succeeded))
        monitor.checkBudgetAfterCall(at: now)

        let postsAfter = try source.newest(50).filter { $0.kind == .post }
        #expect(postsAfter.count == 1)
        #expect(postsAfter[0].post?.isSelfNotice == true)
        #expect(postsAfter[0].post?.workflowID == nil)
        #expect(postsAfter[0].post?.noticeKind == .budgetWarning)
        #expect(postsAfter[0].post?.needsAttention == true)
        #expect(postsAfter[0].text.hasPrefix("Estimated Gemini spend"))

        // Even over 100% of Budget, Zwei never pauses, steps down or refuses work.
        let router = ScriptedRouter()
        router.script(.neon)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Still answering on Neon!"))
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), router: router, retryDelay: .zero,
                activity: activity, monthlyBudgetUSD: { 10.0 }))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("Keep going")
        var settled: SourceEntry?
        for _ in 0..<200 {
            if let r = try source.entries(targeting: message.id).last(where: { $0.kind == .reply }) {
                settled = r
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let reply = try #require(settled)
        #expect(reply.status == .complete)
        #expect(reply.author == Brain.neon.model)
        #expect(reply.text == "Still answering on Neon!")
    }

    @Test func http402FailsWithRetryAndMakesOneNeedsYouPost() async throws {
        // Publishing the reply precedes the self-notice. Exercise that timing window deliberately.
        let appends = Mutex(0)
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: {
            let count = appends.withLock { $0 += 1; return $0 }
            if count == 3 { Thread.sleep(forTimeInterval: 0.05) }
            return Date()
        })
        let activity = try ActivityStore.open(at: nil, device: EngineHarness.device)
        let router = ScriptedRouter()
        router.script(.hydrogen, .hydrogen)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .failure("HTTP 402 Payment Required: monthly spend cap reached"),
            .failure("HTTP 402 Payment Required: monthly spend cap reached"))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), router: router, retryDelay: .zero,
                activity: activity))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("Hello")
        var firstReply: SourceEntry?
        for _ in 0..<200 {
            if let r = try source.entries(targeting: message.id).last(where: { $0.kind == .reply }) {
                firstReply = r
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await eventually(.seconds(2)) { await engine.inFlight == nil ? true : nil }
        #expect(firstReply?.status?.isRetryable == true)

        let postsAfterFirst = try source.newest(50).filter { $0.kind == .post }
        #expect(postsAfterFirst.count == 1)
        let post = try #require(postsAfterFirst.first)
        #expect(post.post?.isSelfNotice == true)
        #expect(post.post?.noticeKind == .spendCapReached)
        #expect(post.post?.needsAttention == true)

        // Retrying while still capped fails with Retry again, without making a duplicate Post.
        try await engine.retry()
        for _ in 0..<200 {
            let replies = try source.entries(targeting: message.id).filter { $0.kind == .reply }
            if replies.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await eventually(.seconds(2)) { await engine.inFlight == nil ? true : nil }
        let postsAfterRetry = try source.newest(50).filter { $0.kind == .post }
        #expect(postsAfterRetry.count == 1)
    }

    @Test func persistent429FailsWithRetryAndMakesOnePostWhileSpendRate429ClearsUnseen() async throws {
        // 1. Spend-rate 429 that clears on backoff retry: succeeds unseen, NO Post.
        let source1 = try SourceStore.open(at: nil, device: EngineHarness.device)
        let router1 = ScriptedRouter()
        router1.script(.hydrogen)
        let gemini1 = ScriptedProvider.gemini()
        gemini1.script(
            .failure("HTTP 429 RESOURCE_EXHAUSTED: spend-rate limit ($10 per 10 minutes)"),
            .text("Cleared after backoff."))
        let engine1 = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source1, providers: .scripted([gemini1]), router: router1, retryDelay: .zero))
        defer { Task { try? await engine1.close() } }

        let msg1 = try await engine1.send("Burst request")
        var reply1: SourceEntry?
        for _ in 0..<200 {
            if let r = try source1.entries(targeting: msg1.id).last(where: { $0.kind == .reply }) {
                reply1 = r
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await eventually(.seconds(2)) { await engine1.inFlight == nil ? true : nil }
        #expect(reply1?.status == .complete)
        #expect(reply1?.text == "Cleared after backoff.")
        #expect(try source1.newest(50).filter { $0.kind == .post }.isEmpty)

        // 2. Persistent 429 that won't clear: fails with Retry and makes ONE Post.
        // Source records the reply and the cap Post separately. Widen that real timing window so this test
        // cannot mistake seeing the reply for the Turn (including its self-notice) having settled.
        let appends = Mutex(0)
        let source2 = try SourceStore.open(at: nil, device: EngineHarness.device, clock: {
            let count = appends.withLock { $0 += 1; return $0 }
            if count == 3 { Thread.sleep(forTimeInterval: 0.05) }
            return Date()
        })
        let gemini2 = ScriptedProvider.gemini()
        gemini2.script(
            .failure("HTTP 429 RESOURCE_EXHAUSTED"),
            .failure("HTTP 429 RESOURCE_EXHAUSTED"))
        let engine2 = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source2, providers: .scripted([gemini2]), retryDelay: .zero))
        defer { Task { try? await engine2.close() } }

        let msg2 = try await engine2.send("Persistent 429", force: .hydrogen)
        var reply2: SourceEntry?
        for _ in 0..<200 {
            if let r = try source2.entries(targeting: msg2.id).last(where: { $0.kind == .reply }) {
                reply2 = r
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await eventually(.seconds(2)) { await engine2.inFlight == nil ? true : nil }
        #expect(reply2?.status?.isRetryable == true)
        let posts = try source2.newest(50).filter { $0.kind == .post }
        #expect(posts.count == 1)
        let post = try #require(posts.first)
        #expect(post.post?.isSelfNotice == true)
        #expect(post.post?.noticeKind == .spendCapReached)
        #expect(post.post?.needsAttention == true)
    }
}
