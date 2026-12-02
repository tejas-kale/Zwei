import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Stop, Retry, provider failures and the per-call watchdog.
@Suite struct ReplyLifecycleTests {
    @Test func laterMessagesCarryTheEarlierTurns() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Teal it is."), .text("You said teal."))
        let harness = try await EngineHarness.make(providers: [gemini])

        try await harness.engine.send("My colour is teal")
        _ = try await harness.settledReply(number: 1)
        try await harness.engine.send("What is my colour?")
        _ = try await harness.settledReply(number: 2)

        #expect(
            gemini.requests.last?.transcript.map(\.text) == ["My colour is teal", "Teal it is.", "What is my colour?"])
    }

    @Test func stoppingKeepsTheTextSoFar() async throws {
        let gemini = ScriptedProvider.gemini(tokensPerSecond: 20)
        let long = (1...80).map { "word\($0)" }.joined(separator: " ")
        gemini.script(.text(long))
        let harness = try await EngineHarness.make(providers: [gemini])

        try await harness.engine.send("Tell me a long story")
        try await harness.waitForStreaming()
        try await harness.engine.stop()
        let reply = try await harness.settledReply()

        #expect(reply.status == .stopped)
        #expect(!reply.text.isEmpty)
        #expect(long.hasPrefix(reply.text))
        #expect(reply.text != long)
        #expect(try harness.chat().last == reply)
    }

    @Test func aFailedReplyCanBeRetriedWithoutRepeatingThePrompt() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .text("First answer."), .failure("Rate limit reached: test"), .failure("Rate limit reached: test"),
            .text("Second answer."))
        let harness = try await EngineHarness.make(providers: [gemini])
        try await harness.engine.send("One")
        _ = try await harness.settledReply(number: 1)

        let two = try await harness.engine.send("Two", force: .hydrogen)
        let failed = try await harness.settledReply(number: 2)
        guard case .failed(.providerError(let detail)) = failed.status else {
            Issue.record("Expected a provider error, got \(String(describing: failed.status))")
            return
        }
        #expect(detail.contains("Rate limit reached"))

        try await harness.engine.retry()
        let retried = try await harness.settledReply(number: 3)

        // Source keeps both replies; the Chat shows the retried one in the failed one's place.
        #expect(retried.target == two.id)
        #expect(retried.status == .complete)
        #expect(retried.text == "Second answer.")
        #expect(try harness.source.entries(targeting: two.id) == [failed, retried])
        #expect(
            try harness.chat().filter { $0.kind != .post }.map(\.text) == [
                "One", "First answer.", "Two", "Second answer.",
            ])
        #expect(gemini.requests.last?.transcript.map(\.text) == ["One", "First answer.", "Two"])
    }

    @Test func retryNeedsAStoppedOrFailedReply() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Fine."))
        let harness = try await EngineHarness.make(providers: [gemini])
        await #expect(throws: TurnError.nothingToRetry) { try await harness.engine.retry() }
        try await harness.engine.send("Hi")
        _ = try await harness.settledReply()
        await #expect(throws: TurnError.nothingToRetry) { try await harness.engine.retry() }
    }

    @Test func aStalledCallTimesOutAndTheChatKeepsWorking() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.stall(for: .seconds(4)), .stall(for: .seconds(4)), .text("Back again."))
        let harness = try await EngineHarness.make(
            providers: [gemini],
            callTimeout: CallTimeout(idle: .milliseconds(400), total: .seconds(3)))

        let started = ContinuousClock.now
        try await harness.engine.send("Hello?", force: .hydrogen)
        let timedOut = try await harness.settledReply(number: 1)
        #expect(timedOut.status == .failed(.timedOut))
        #expect(ContinuousClock.now - started < .seconds(2))

        // The stalled calls are still busy for a few seconds; the retry must not wait for them.
        try await harness.engine.retry()
        let answered = try await harness.settledReply(number: 2)
        #expect(answered.status == .complete)
        #expect(answered.text == "Back again.")
        #expect(ContinuousClock.now - started < .seconds(4))
    }

    @Test func aReplyCutOffByAnAppExitIsMarkedInterruptedAndCanBeRetried() async throws {
        // The app quit mid-Turn: Source holds this device's message and no reply.
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let message = try source.append(.message("Still there?"))
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Yes."))
        let harness = try await EngineHarness.make(providers: [gemini], source: source)

        let interrupted = try #require(try source.entries(targeting: message.id).last)
        #expect(interrupted.status == .failed(.interrupted))
        try await harness.engine.retry()
        let reply = try await harness.settledReply()
        #expect(reply.text == "Yes.")
        #expect(reply.target == message.id)
        #expect(gemini.receivedPrompts == ["Still there?"])
    }

    @Test func aSecondSendWaitsForTheReplyInFlight() async throws {
        let gemini = ScriptedProvider.gemini(tokensPerSecond: 10)
        gemini.script(.text("A slow and steady answer that takes a while."))
        let harness = try await EngineHarness.make(providers: [gemini])
        try await harness.engine.send("First")
        await #expect(throws: TurnError.replyInProgress) { try await harness.engine.send("Second") }
        try await harness.engine.stop()
    }
}
