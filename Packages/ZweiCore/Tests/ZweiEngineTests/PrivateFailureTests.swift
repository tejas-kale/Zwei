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
    @Test func failingPrivateTurnRetriesOnceOnTheDeviceThenFailsWithoutCallingGemini() async throws {
        let gemini = ScriptedProvider.gemini()
        let local = ScriptedLocalModelRuntime()
        local.script(.failure("503 UNAVAILABLE"), .failure("503 UNAVAILABLE"))
        let harness = try await EngineHarness.make(providers: [gemini], localModel: local)

        try await harness.engine.send("Hello", force: .private)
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

        let message = try await harness.engine.send("Hello", force: .private)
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

    @Test func hungPrivateCallTimesOutAndShowsTheErrorWithoutCallingGemini() async throws {
        let gemini = ScriptedProvider.gemini()
        let local = ScriptedLocalModelRuntime()
        local.script(.stall, .stall)
        let harness = try await EngineHarness.make(
            providers: [gemini], callTimeout: CallTimeout(idle: .milliseconds(200), total: .seconds(1)),
            localModel: local)

        try await harness.engine.send("Hello", force: .private)
        let reply = try await harness.settledReply()

        #expect(reply.status == .failed(.timedOut))
        #expect(reply.status?.isRetryable == true)
        #expect(reply.author?.brain == .private)
        #expect(local.prompts.count == 2, "one retry on the device, as a forced Turn gets")
        #expect(gemini.requests.isEmpty)
    }
}
