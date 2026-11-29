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
}
