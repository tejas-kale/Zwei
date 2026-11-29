import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Stop, retry, provider failures and the per-call watchdog.
@Suite struct ReplyLifecycleTests {
    @Test func laterMessagesCarryTheEarlierTurns() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Teal it is."), .text("You said teal."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My colour is teal", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)
        try await harness.engine.send("What is my colour?", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 2, in: chat.id)

        #expect(apple.requests.last?.transcript.map(\.text) == ["My colour is teal", "Teal it is.", "What is my colour?"])
    }

    @Test func stoppingKeepsTheTextSoFar() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"], tokensPerSecond: 20)
        let long = (1...80).map { "word\($0)" }.joined(separator: " ")
        apple.script(.text(long))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Tell me a long story", label: .p1, in: chat.id)
        try await harness.waitForStreaming(in: chat.id)
        try await harness.engine.stop(in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .stopped)
        #expect(!reply.text.isEmpty)
        #expect(long.hasPrefix(reply.text))
        #expect(reply.text != long)
        #expect(try await harness.engine.messages(in: chat.id).last == reply)
    }

    @Test func aFailedReplyCanBeRetriedWithoutRepeatingThePrompt() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("First answer."), .failure("Rate limit reached: test"), .text("Second answer."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("One", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        try await harness.engine.send("Two", label: .p1, in: chat.id)
        let failed = try await harness.settledReply(number: 2, in: chat.id)
        guard case .failed(.providerError(let detail)) = failed.status else {
            Issue.record("Expected a provider error, got \(failed.status)")
            return
        }
        #expect(detail.contains("Rate limit reached"))

        try await harness.engine.retry(in: chat.id)
        let retried = try await harness.settledReply(number: 3, in: chat.id)

        #expect(retried.id == failed.id)
        #expect(retried.status == .complete)
        #expect(retried.text == "Second answer.")
        #expect(
            try await harness.engine.messages(in: chat.id).map(\.text) == ["One", "First answer.", "Two", "Second answer."])
        #expect(apple.requests.last?.transcript.map(\.text) == ["One", "First answer.", "Two"])
    }

    @Test func retryNeedsAStoppedOrFailedReply() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Fine."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let chat = try await harness.engine.newChat()
        await #expect(throws: ChatEngineError.nothingToRetry(chat.id)) { try await harness.engine.retry(in: chat.id) }
        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)
        await #expect(throws: ChatEngineError.nothingToRetry(chat.id)) { try await harness.engine.retry(in: chat.id) }
    }

    @Test func aStalledCallTimesOutAndTheChatKeepsWorking() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.stall(for: .seconds(4)), .text("Back again."))
        let harness = try await EngineHarness.make(
            providers: [apple], model: .appleOnDevice,
            callTimeout: CallTimeout(idle: .milliseconds(400), total: .seconds(3)))
        let chat = try await harness.engine.newChat()

        let started = ContinuousClock.now
        try await harness.engine.send("Hello?", label: .p1, in: chat.id)
        let timedOut = try await harness.settledReply(number: 1, in: chat.id)
        #expect(timedOut.status == .failed(.timedOut))
        #expect(ContinuousClock.now - started < .seconds(2))

        // The stalled call is still busy for a few seconds; the retry must not wait for it.
        try await harness.engine.retry(in: chat.id)
        let answered = try await harness.settledReply(number: 2, in: chat.id)
        #expect(answered.status == .complete)
        #expect(answered.text == "Back again.")
        #expect(ContinuousClock.now - started < .seconds(4))
    }

    @Test func aReplyCutOffByAnAppExitIsMarkedInterruptedAndCanBeRetried() async throws {
        let chat = ChatSummary(title: "Cut off", createdAt: Date())
        let store = InMemoryChatStore([
            StoredChat(
                summary: chat,
                messages: [
                    ChatMessage(
                        chatID: chat.id, role: .user, text: "Still there?", label: .p1, status: .complete,
                        createdAt: Date()),
                    ChatMessage(chatID: chat.id, role: .assistant, text: "Half a", status: .streaming, createdAt: Date()),
                ])
        ])
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Yes."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice, store: store)

        #expect(try await harness.engine.messages(in: chat.id).last?.status == .failed(.interrupted))
        try await harness.engine.retry(in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)
        #expect(reply.text == "Yes.")
        #expect(apple.receivedPrompts == ["Still there?"])
    }

    @Test func aSecondSendWaitsForTheReplyInFlight() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"], tokensPerSecond: 10)
        apple.script(.text("A slow and steady answer that takes a while."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("First", label: .p1, in: chat.id)
        await #expect(throws: ChatEngineError.replyInProgress(chat.id)) {
            try await harness.engine.send("Second", label: .p1, in: chat.id)
        }
        try await harness.engine.stop(in: chat.id)
    }
}
