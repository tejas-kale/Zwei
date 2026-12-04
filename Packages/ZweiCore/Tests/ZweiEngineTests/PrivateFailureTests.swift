import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiSource

/// Private failures (#99): when the local model fails, nothing goes to Gemini unless you choose it. A Private Turn
/// never steps up; it retries only where a forced Turn would, then ends with an error you can Retry or Send with
/// Gemini.
@Suite struct PrivateFailureTests {
    @Test func reopeningAnInterruptedPrivateRetryKeepsItsPrivateOrigin() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let message = try source.append(.message("Still there?"))
        let previous = try source.append(NewEntry(
            kind: .reply, target: message.id, text: "", status: .failed(.timedOut), author: Brain.private.model))
        // The local marker was committed before the interrupted retry entered the model.
        let marker = try JSONEncoder().encode([
            "message": message.id, "previousReply": previous.id,
        ])
        try source.setLocalValue(marker, for: "engine.pendingPrivateTurn")
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Answered by Gemini."))
        let harness = try await EngineHarness.make(providers: [gemini], source: source)

        let interrupted = try #require(try source.entries(targeting: message.id).last)
        #expect(interrupted.status == .failed(.interrupted))
        #expect(interrupted.author?.brain == .private)
        #expect(interrupted.turn?.origin == .private)
        #expect(gemini.requests.isEmpty)

        await #expect(throws: TurnError.nothingToRetry) {
            try await harness.engine.sendWithGemini(replyID: previous.id)
        }
        try await harness.engine.sendWithGemini(replyID: interrupted.id)
        let reply = try await harness.settledReply()
        #expect(reply.target == message.id)
        #expect(reply.text == "Answered by Gemini.")
    }

    @Test func failingPrivateTurnRetriesOnceOnTheDeviceThenFailsWithoutCallingGemini() async throws {
        let gemini = ScriptedProvider.gemini()
        let local = ScriptedLocalModelRuntime()
        local.script(.failure("503 UNAVAILABLE"), .failure("503 UNAVAILABLE"))
        let harness = try await EngineHarness.make(providers: [gemini], localModel: local)

        try await harness.engine.sendPrivately("Hello")
        let reply = try await harness.settledReply()

        #expect(gemini.requests.isEmpty, "no Gemini Brain was called")
        #expect(local.prompts.count == 2, "one retry on the device, as a forced Turn gets")
        #expect(reply.author?.brain == .private)
        #expect(reply.turn?.origin == .private)
        guard case .failed(.providerError) = reply.status else {
            Issue.record("expected a provider error, got \(String(describing: reply.status))")
            return
        }
        #expect(reply.status?.isRetryable == true)
    }

    @Test func sendWithGeminiRoutesTheFailedTurnAsAnOrdinaryTurn() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Answered by Gemini."))
        let router = ScriptedRouter()
        let local = ScriptedLocalModelRuntime()
        local.script(.failure("503 UNAVAILABLE"), .failure("503 UNAVAILABLE"))
        let harness = try await EngineHarness.make(providers: [gemini], router: router, localModel: local)

        let message = try await harness.engine.sendPrivately("Hello")
        _ = try await harness.settledReply()
        try await harness.engine.sendWithGemini()
        let reply = try await harness.settledReply(number: 2)

        #expect(router.requests.count == 1, "the retry is routed")
        #expect(local.prompts.count == 2, "the device's model is not asked again")
        #expect(reply.target == message.id)
        #expect(reply.status == .complete)
        #expect(reply.text == "Answered by Gemini.")
        #expect(reply.author?.brain?.isGemini == true)
        #expect(reply.turn?.origin == .routed)
    }

    @Test(arguments: [false, true])
    func retryCanAnswerAfterThePrivateSessionLosesItsTask(useGemini: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try SourceStore.open(at: directory.appendingPathComponent("source.sqlite"), device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Answered by Gemini."))
        let local = ScriptedLocalModelRuntime(delay: .milliseconds(120))
        local.script(.text("This stream will lose its stored task before settling."))
        let harness = try await EngineHarness.make(
            providers: [gemini], source: source,
            callTimeout: CallTimeout(idle: .milliseconds(700), total: .seconds(2)), localModel: local)

        let message = try await harness.engine.sendPrivately("Hello")
        try await harness.waitForStreaming()
        // Simulate the missing task reported by the Kit while the Private call is running.
        try source.deleteKitConversations(keeping: -1)
        let failure = try await harness.settledReply()
        #expect(failure.status?.isRetryable == true)
        #expect(gemini.requests.isEmpty)

        if useGemini {
            try await harness.engine.sendWithGemini()
        } else {
            local.script(.text("Answered privately."))
            try await harness.engine.retryPrivately()
        }
        let answer = try await harness.settledReply(number: 2)
        #expect(answer.target == message.id)
        #expect(answer.text == (useGemini ? "Answered by Gemini." : "Answered privately."))
        #expect(answer.status == .complete)
        #expect(gemini.requests.count == (useGemini ? 1 : 0))
        try? await harness.engine.close()
        source.close()
    }

    @Test func hungPrivateCallTimesOutAndShowsTheErrorWithoutCallingGemini() async throws {
        let gemini = ScriptedProvider.gemini()
        let local = ScriptedLocalModelRuntime()
        local.script(.stall, .stall)
        let harness = try await EngineHarness.make(
            providers: [gemini], callTimeout: CallTimeout(idle: .milliseconds(200), total: .seconds(1)),
            localModel: local)

        try await harness.engine.sendPrivately("Hello")
        let reply = try await harness.settledReply()

        #expect(reply.status == .failed(.timedOut))
        #expect(reply.status?.isRetryable == true)
        #expect(reply.author?.brain == .private)
        #expect(local.prompts.count == 2, "one retry on the device, as a forced Turn gets")
        #expect(gemini.requests.isEmpty)
    }
}
