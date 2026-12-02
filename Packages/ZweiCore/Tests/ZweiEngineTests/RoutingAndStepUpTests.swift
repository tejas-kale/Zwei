import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct RoutingAndStepUpTests {
    private struct RouterDown: Error {}

    private func startedBrains(in harness: EngineHarness, for message: EntryID) -> [Brain] {
        harness.events.compactMap { event in
            if case .replyStarted(let reply) = event, reply.message == message {
                return reply.author.brain
            }
            return nil
        }
    }

    @Test func routingChoosesBrainAndPassesLastEightSourceEntries() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        // Seed 10 entries (5 message/reply pairs) in Source before our message.
        var lastMessageID: EntryID?
        for i in 1...10 {
            if i.isMultiple(of: 2) {
                try source.append(NewEntry(kind: .reply, target: lastMessageID, text: "seed-\(i)", status: .complete))
            } else {
                let msg = try source.append(NewEntry(kind: .message, text: "seed-\(i)"))
                lastMessageID = msg.id
            }
        }

        let router = ScriptedRouter()
        router.script(.lite)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Quick answer."))
        let harness = try await EngineHarness.make(providers: [gemini], source: source, router: router)

        _ = try await harness.engine.send("What is 2 + 2?")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.author == Brain.lite.model)
        #expect(reply.turn?.origin == .routed)
        #expect(reply.turn?.durationMs != nil)
        #expect(router.requests.count == 1)
        #expect(router.requests[0].message == "What is 2 + 2?")
        #expect(router.requests[0].recentEntries.count == 8)
        #expect(router.requests[0].recentEntries.map(\.text) == (3...10).map { "seed-\($0)" })
    }

    @Test func routerFailureFallsBackToHydrogen() async throws {
        let router = ScriptedRouter()
        router.scriptFailure(RouterDown())
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Hydrogen fallback."))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        _ = try await harness.engine.send("Hello")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.author == Brain.hydrogen.model)
        #expect(reply.turn?.origin == .routed)
    }

    @Test func forceSkipsRoutingAndNeverStepsUp() async throws {
        let router = ScriptedRouter()
        router.script(.hydrogen)
        let gemini = ScriptedProvider.gemini()
        // Lite fails twice (initial attempt + 1 retry on Lite); must NOT step up to Hydrogen.
        gemini.script(
            .failure("HTTP 429 RESOURCE_EXHAUSTED"),
            .failure("HTTP 429 RESOURCE_EXHAUSTED"),
            .text("Should never be reached"))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        let message = try await harness.engine.send("Force lite", force: .lite)
        let reply = try await harness.settledReply()

        #expect(router.requests.isEmpty)
        #expect(startedBrains(in: harness, for: message.id) == [.lite])
        #expect(gemini.requests.count == 2)
        #expect(reply.author == Brain.lite.model)
        #expect(reply.turn?.origin == .forced)
        guard case .failed(.providerError) = reply.status else {
            Issue.record("Expected failed status, got \(String(describing: reply.status))")
            return
        }
    }

    @Test func forceSuccessMarksReplyAsForced() async throws {
        let router = ScriptedRouter()
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Deep answer."))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        _ = try await harness.engine.send("Think hard", force: .neon)
        let reply = try await harness.settledReply()

        #expect(router.requests.isEmpty)
        #expect(reply.status == .complete)
        #expect(reply.author == Brain.neon.model)
        #expect(reply.turn?.origin == .forced)
    }

    @Test func retriesSameBrainOnceBeforeSteppingUp() async throws {
        let router = ScriptedRouter()
        router.script(.lite)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.failure("HTTP 429 RESOURCE_EXHAUSTED"), .text("Succeeded on retry."))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        let message = try await harness.engine.send("Hi")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text == "Succeeded on retry.")
        #expect(reply.author == Brain.lite.model)
        #expect(reply.turn?.origin == .routed)
        #expect(startedBrains(in: harness, for: message.id) == [.lite])
        #expect(gemini.requests.count == 2)
    }

    @Test func stepsUpLiteToHydrogenToNeon() async throws {
        let router = ScriptedRouter()
        router.script(.lite)
        let gemini = ScriptedProvider.gemini()
        // Lite fails twice, Hydrogen fails twice, Neon succeeds on first try.
        gemini.script(
            .failure("HTTP 429 RESOURCE_EXHAUSTED"),
            .failure("HTTP 429 RESOURCE_EXHAUSTED"),
            .failure("HTTP 503 Service Unavailable"),
            .failure("HTTP 503 Service Unavailable"),
            .text("Answered by Neon."))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        let message = try await harness.engine.send("Need help")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text == "Answered by Neon.")
        #expect(reply.author == Brain.neon.model)
        #expect(reply.turn?.origin == .steppedUp(from: .lite))
        #expect(startedBrains(in: harness, for: message.id) == [.lite, .hydrogen, .neon])
        #expect(gemini.requests.count == 5)
    }

    @Test func stepsUpNeonToHydrogen() async throws {
        let router = ScriptedRouter()
        router.script(.neon)
        let gemini = ScriptedProvider.gemini()
        // Neon fails twice, Hydrogen succeeds on first try.
        gemini.script(
            .failure("HTTP 503 Service Unavailable"),
            .failure("HTTP 503 Service Unavailable"),
            .text("Answered by Hydrogen."))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        let message = try await harness.engine.send("Hard task")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text == "Answered by Hydrogen.")
        #expect(reply.author == Brain.hydrogen.model)
        #expect(reply.turn?.origin == .steppedUp(from: .neon))
        #expect(startedBrains(in: harness, for: message.id) == [.neon, .hydrogen])
        #expect(gemini.requests.count == 3)
    }

    @Test func afterToolCallRetriesSameBrainOnceAndDoesNotStepUp() async throws {
        let router = ScriptedRouter()
        router.script(.lite)
        let gemini = ScriptedProvider.gemini()
        // Attempt 0: Lite calls echo tool, then fails on follow-up.
        // Attempt 1 (retry same Brain): Lite fails again -> must NOT step up to Hydrogen.
        gemini.script(
            .toolCall("echo", ["q": "test"]),
            .failure("HTTP 503 Service Unavailable"),
            .failure("HTTP 503 Service Unavailable"),
            .text("Should not step up"))
        let echo = ChatTool(name: "echo", description: "Echoes q", parameters: ["q": "text"]) { args, _ in
            "echo:\(args["q"] ?? "")"
        }
        let harness = try await EngineHarness.make(providers: [gemini], router: router, tools: [echo])

        let message = try await harness.engine.send("Run echo")
        let reply = try await harness.settledReply()

        #expect(startedBrains(in: harness, for: message.id) == [.lite])
        #expect(reply.author == Brain.lite.model)
        #expect(reply.status?.isRetryable == true)
        #expect(gemini.requests.count == 3)
    }

    @Test func oneBrainRunsWholeTurnIncludingToolCalls() async throws {
        let router = ScriptedRouter()
        router.script(.neon)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("echo", ["q": "hi"]), .text("Tool said echo:hi"))
        let echo = ChatTool(name: "echo", description: "Echoes q", parameters: ["q": "text"]) { args, _ in
            "echo:\(args["q"] ?? "")"
        }
        let harness = try await EngineHarness.make(providers: [gemini], router: router, tools: [echo])

        let message = try await harness.engine.send("Use echo")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.author == Brain.neon.model)
        #expect(reply.text == "Tool said echo:hi")
        #expect(startedBrains(in: harness, for: message.id) == [.neon])
        #expect(gemini.requests.count == 2)
    }

    @Test func quotaExhaustedDoesNotRetryOrStepUp() async throws {
        let router = ScriptedRouter()
        router.script(.lite)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .failure("HTTP 402 Payment Required: monthly spend cap reached"),
            .text("Should never be reached"))
        let harness = try await EngineHarness.make(providers: [gemini], router: router)

        let message = try await harness.engine.send("Hello")
        let reply = try await harness.settledReply()

        #expect(startedBrains(in: harness, for: message.id) == [.lite])
        #expect(gemini.requests.count == 1)
        #expect(reply.author == Brain.lite.model)
        #expect(reply.status?.isRetryable == true)
    }
}
