import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// OpenRouter: zero data retention on every request, falling back down the model list on rate limits, and stopping at
/// spending limits.
@Suite struct OpenRouterTests {
    static let sonnet = "anthropic/claude-sonnet-4.5"
    static let gpt = "openai/gpt-5"

    @Test func everyOpenRouterRequestRequiresZeroRetention() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("Hello from OpenRouter."))
        let harness = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]))
        try await harness.engine.setOpenRouterKey("sk-or-test")
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "Hello from OpenRouter.")
        #expect(reply.author == .openRouter(Self.sonnet))
        let request = try #require(openRouter.requests.first)
        #expect(request.model == Self.sonnet)
        #expect(request.requiresZeroRetention)
        #expect(request.dataCollection == "deny")
        #expect(request.apiKey == "sk-or-test")
        #expect(request.prompt == "Hi")
    }

    @Test func aRateLimitMovesToTheNextModelOnTheList() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.rateLimited, .text("From the second model."))
        let harness = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From the second model.")
        #expect(reply.author == .openRouter(Self.gpt))
        #expect(openRouter.requests.map(\.model) == [Self.sonnet, Self.gpt])
        #expect(openRouter.requests.map(\.requiresZeroRetention) == [true, true])
        // The prompt is sent once per call, never twice in one transcript.
        #expect(openRouter.requests.map(\.prompt) == ["Hi", "Hi"])
        #expect(try await harness.engine.messages(in: chat.id).map(\.text) == ["Hi", "From the second model."])
    }

    @Test func rateLimitsOnEveryModelEndTheReply() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.rateLimited, .rateLimited)
        let harness = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        guard case .failed(.providerError(let detail)) = reply.status else {
            Issue.record("Expected a provider error, got \(reply.status)")
            return
        }
        #expect(detail.localizedCaseInsensitiveContains("rate limit"))
        #expect(openRouter.requests.map(\.model) == [Self.sonnet, Self.gpt])
    }

    @Test(arguments: [ScriptedOpenRouterReply.outOfCredits, .budgetLimitReached])
    func aSpendingLimitEndsTheReplyWithoutRetrying(_ refusal: ScriptedOpenRouterReply) async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(refusal, .text("Should never be asked."))
        let harness = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet, Self.gpt]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        guard case .failed(.spendingLimit(let detail)) = reply.status else {
            Issue.record("Expected a spending-limit failure, got \(reply.status)")
            return
        }
        #expect(!detail.isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(openRouter.requests.count == 1)
    }

    @Test func anOpenRouterProviderWithoutZeroRetentionIsNeverCalled() async throws {
        // A provider that claims to be OpenRouter but was not registered with the zero-retention routing.
        let plain = ScriptedProvider(id: "openrouter", models: [Self.sonnet])
        plain.script(.text("I keep everything."))
        let harness = try await EngineHarness.make(
            providers: [plain], routing: .pinned(ModelID(provider: "openrouter", model: Self.sonnet)))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.zeroRetentionRequired))
        #expect(plain.requests.isEmpty)
    }

    @Test func anOpenRouterModelOffTheListIsNeverCalled() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("Unlisted."))
        let harness = try await EngineHarness.make(
            providers: [], routing: .pinned(.openRouter("meta-llama/llama-4")),
            openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.zeroRetentionRequired))
        #expect(openRouter.requests.isEmpty)
    }

    @Test func configureOpenRouterModelsUpdatesRoutingAndZDRGateLive() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From updated model."))
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]))
        try await harness.engine.setOpenRouterKey("sk-or-live-update")
        try await harness.engine.configureOpenRouterModels(["openai/gpt-4.1", Self.sonnet])

        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Hello updated list", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.author == .openRouter("openai/gpt-4.1"))
        #expect(openRouter.requests.first?.model == "openai/gpt-4.1")
        #expect(openRouter.requests.first?.requiresZeroRetention == true)
    }

    @Test func preferredModelRoutesToChosenModelAndPreservesP2Approval() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From preferred P1."), .text("From approved P2."))
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet, "openai/gpt-4.1"]))
        try await harness.engine.setOpenRouterKey("sk-or-preferred")

        let p1Chat = try await harness.engine.newChat()
        try await harness.engine.send(
            "Use second model", label: .p1, preferredModel: .openRouter("openai/gpt-4.1"), in: p1Chat.id)
        let p1Reply = try await harness.settledReply(in: p1Chat.id)
        #expect(p1Reply.status == .complete)
        #expect(p1Reply.author == .openRouter("openai/gpt-4.1"))

        let p2Chat = try await harness.engine.newChat()
        try await harness.engine.send(
            "Sensitive prompt", label: .p2, preferredModel: .openRouter("openai/gpt-4.1"), in: p2Chat.id)
        let approval = try await harness.approvalRequest(in: p2Chat.id)
        #expect(approval.model == .openRouter("openai/gpt-4.1"))
        try await harness.engine.approve(approval.id)
        let p2Reply = try await harness.settledReply(in: p2Chat.id)
        #expect(p2Reply.status == .complete)
        #expect(p2Reply.author == .openRouter("openai/gpt-4.1"))
    }
}
