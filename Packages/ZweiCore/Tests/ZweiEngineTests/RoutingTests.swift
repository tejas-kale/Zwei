import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// P0 and P1 routing: Private Cloud Compute first, OpenRouter when PCC fails, when I ask for a stronger model, or
/// when the app has no PCC entitlement.
@Suite struct RoutingTests {
    static let sonnet = OpenRouterTests.sonnet
    static let gpt = OpenRouterTests.gpt

    @Test(arguments: [Tier.p0, .p1])
    func aP0OrP1MessageIsAnsweredByPrivateCloudCompute(_ tier: Tier) async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("From PCC."))
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: tier, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From PCC.")
        #expect(reply.author == .applePrivateCloudCompute)
        #expect(apple.receivedPrompts == ["Hi"])
        #expect(openRouter.requests.isEmpty)
        // The reply shows PCC from the moment it starts.
        #expect(harness.events.contains { event in
            if case .messageAdded(let added) = event, added.role == .assistant {
                return added.author == .applePrivateCloudCompute
            }
            return false
        })
    }

    /// PCC failures, in the kit's wording for Apple's errors.
    static let pccFailures: [ScriptedReply] = [
        .failure("Private Cloud Compute quota limit reached until 2026-11-30T00:00:00Z: daily limit"),
        .failure("The input exceeds the context window: 40000 tokens, limit 32768"),
        .failure("Network error reaching Private Cloud Compute: offline"),
    ]

    @Test(arguments: pccFailures)
    func aPCCFailureFallsBackToOpenRouter(_ failure: ScriptedReply) async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Earlier answer."), failure)
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From OpenRouter."))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]), auditLog: audit)
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("First", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        try await harness.engine.send("Second", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 2, in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From OpenRouter.")
        #expect(reply.author == .openRouter(Self.sonnet))
        #expect(apple.receivedPrompts == ["First", "Second"])
        #expect(openRouter.requests.map(\.model) == [Self.sonnet])
        #expect(openRouter.requests.map(\.requiresZeroRetention) == [true])
        // OpenRouter gets the whole chat, with the prompt once.
        #expect(openRouter.requests.map(\.prompt) == ["Second"])
        #expect(try await harness.engine.messages(in: chat.id).map(\.text) == ["First", "Earlier answer.", "Second", "From OpenRouter."])
        let records = try await eventually(.seconds(5)) {
            let records = try await audit.records()
            return records.count >= 3 ? records : nil
        }
        #expect(records.map(\.model) == [.applePrivateCloudCompute, .applePrivateCloudCompute, .openRouter(Self.sonnet)])
        #expect(records.map(\.succeeded) == [true, false, true])
    }

    @Test func aLongChatThatOverflowsPCCEscalatesRatherThanBeingCompacted() async throws {
        // Enough history (about 30K tokens) that the kit could summarise older turns to make room.
        let long = String(repeating: "Lots of detail about the trip. ", count: 4_000)
        let apple = ScriptedProvider.apple(tokensPerSecond: nil)
        apple.script(
            .text(long), .failure("The input exceeds the context window: 40000 tokens, limit 32768"),
            .text("A summary PCC should never be asked for."), .text("PCC should not be asked again."))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From OpenRouter."))
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Tell me everything", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        try await harness.engine.send("And now?", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 2, in: chat.id)

        #expect(reply.author == .openRouter(Self.sonnet))
        #expect(reply.text == "From OpenRouter.")
        #expect(apple.receivedPrompts == ["Tell me everything", "And now?"])
    }

    @Test func aPCCFailureWithNoOpenRouterEndsTheReplyWithPCCsError() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("Network error reaching Private Cloud Compute: offline"))
        let harness = try await EngineHarness.make(providers: [apple])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.providerError("Network error reaching Private Cloud Compute: offline")))
        #expect(reply.author == .applePrivateCloudCompute)
    }

    @Test func askingAStrongerModelReasksViaOpenRouterAndShowsWhichModelAnswered() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("A weak answer."))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("A stronger answer."))
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]))
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Explain monads", label: .p1, in: chat.id)
        let weak = try await harness.settledReply(number: 1, in: chat.id)

        try await harness.engine.askStronger(in: chat.id)
        let strong = try await harness.settledReply(number: 2, in: chat.id)

        #expect(strong.id == weak.id)
        #expect(strong.status == .complete)
        #expect(strong.text == "A stronger answer.")
        #expect(strong.author == .openRouter(Self.sonnet))
        #expect(apple.receivedPrompts == ["Explain monads"])
        #expect(openRouter.requests.map(\.model) == [Self.sonnet])
        // The question is asked once, without PCC's answer to it.
        #expect(openRouter.requests.map(\.prompt) == ["Explain monads"])
        #expect(try await harness.engine.messages(in: chat.id).map(\.text) == ["Explain monads", "A stronger answer."])
    }

    @Test func askingAStrongerModelOnAP2AnswerIsRefusedAndKeepsTheAnswer() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Private answer."))
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        await #expect(throws: ChatEngineError.noStrongerModel(chat.id)) {
            try await harness.engine.askStronger(in: chat.id)
        }
        #expect(openRouter.requests.isEmpty)
        #expect(try await harness.engine.messages(in: chat.id).map(\.text) == ["My diagnosis", "Private answer."])
    }

    @Test func withoutThePCCEntitlementP0AndP1GoStraightToOpenRouterAndTheEngineSaysSo() async throws {
        let apple = ScriptedProvider.apple()
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From OpenRouter."))
        let harness = try await EngineHarness.make(
            providers: [apple], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.author == .openRouter(Self.sonnet))
        #expect(apple.requests.isEmpty)
        #expect(harness.engine.missingSetup.contains(.privateCloudComputeNotEntitled))
        #expect(
            harness.engine.missingSetup.first { $0 == .privateCloudComputeNotEntitled }?.fallback.contains("OpenRouter")
                == true)
    }

    @Test func withFullSetupNothingIsMissing() async throws {
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            openRouter: .scripted(ScriptedOpenRouter(), models: [Self.sonnet]),
            lmStudio: .scripted(ScriptedLMStudio(), model: "qwen2.5-14b"),
            connections: ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))
        #expect(harness.engine.missingSetup.isEmpty)
    }

    @Test func withNeitherPCCNorOpenRouterAP1ReplyFailsForWantOfAModel() async throws {
        let apple = ScriptedProvider.apple()
        let harness = try await EngineHarness.make(
            providers: [apple], routing: .byTier(privateCloudCompute: .missingEntitlement))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.noModelAvailable))
        #expect(reply.author == nil)
        #expect(apple.requests.isEmpty)
    }

    @Test func aPCCTimeoutFallsBackToOpenRouter() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.stall(for: .seconds(2)))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From OpenRouter."))
        let harness = try await EngineHarness.make(
            providers: [apple], callTimeout: CallTimeout(idle: .milliseconds(300), total: .seconds(5)),
            openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.author == .openRouter(Self.sonnet))
        #expect(openRouter.requests.map(\.prompt) == ["Hi"])
    }
}
