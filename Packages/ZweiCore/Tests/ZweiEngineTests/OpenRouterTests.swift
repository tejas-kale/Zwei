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
            providers: [], model: .openRouter(Self.sonnet),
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

    @Test func anOpenRouterProviderWithoutZeroRetentionIsNeverCalled() async throws {
        // A provider that claims to be OpenRouter but was not registered with the zero-retention routing.
        let plain = ScriptedProvider(id: "openrouter", models: [Self.sonnet])
        plain.script(.text("I keep everything."))
        let harness = try await EngineHarness.make(
            providers: [plain], model: ModelID(provider: "openrouter", model: Self.sonnet))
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
            providers: [], model: .openRouter("meta-llama/llama-4"),
            openRouter: .scripted(openRouter, models: [Self.sonnet]))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.zeroRetentionRequired))
        #expect(openRouter.requests.isEmpty)
    }
}
