import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// P2 routing: on-device first, then Private Cloud Compute; OpenRouter never without an approval.
@Suite struct P2RoutingTests {
    static let sonnet = OpenRouterTests.sonnet

    static let onDeviceFailures: [ScriptedReply] = [
        .failure("The input exceeds the context window: 9000 tokens, limit 8192"),
        .failure("The on-device model is unavailable"),
    ]

    @Test(arguments: onDeviceFailures)
    func anOnDeviceFailureMovesOnToPCC(_ failure: ScriptedReply) async throws {
        let apple = ScriptedProvider.apple()
        apple.script(failure, .text("From PCC."))
        let openRouter = ScriptedOpenRouter()
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet]), auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From PCC.")
        #expect(reply.author == .applePrivateCloudCompute)
        #expect(apple.receivedPrompts == ["My diagnosis", "My diagnosis"])
        #expect(openRouter.requests.isEmpty)
        let records = try await eventually(.seconds(5)) {
            let records = try await audit.records()
            return records.count >= 2 ? records : nil
        }
        #expect(records.map(\.model) == [.appleOnDevice, .applePrivateCloudCompute])
        #expect(records.map(\.tier) == [.p2, .p2])
    }

    @Test func aLongP2ChatThatOverflowsOnDeviceEscalatesRatherThanBeingCompacted() async throws {
        // Enough history (about 30K tokens) that the kit could summarise older turns to make room.
        let long = String(repeating: "Lots of detail about my health. ", count: 4_000)
        let apple = ScriptedProvider.apple(tokensPerSecond: nil)
        apple.script(
            .text(long), .failure("The input exceeds the context window: 30000 tokens, limit 8192"),
            .text("From PCC."))
        let harness = try await EngineHarness.make(providers: [apple])
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Tell me everything", label: .p2, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        try await harness.engine.send("And now?", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(number: 2, in: chat.id)

        #expect(reply.author == .applePrivateCloudCompute)
        #expect(reply.text == "From PCC.")
        #expect(apple.receivedPrompts == ["Tell me everything", "And now?", "And now?"])
    }

    @Test func whenOnDeviceAndPCCBothFailAndThereIsNoOpenRouterTheReplyEndsWithPCCsError() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device failed"), .failure("Network error reaching Private Cloud Compute: offline"))
        let harness = try await EngineHarness.make(providers: [apple])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.providerError("Network error reaching Private Cloud Compute: offline")))
        #expect(reply.author == .applePrivateCloudCompute)
    }

    @Test func withoutThePCCEntitlementAP2OnDeviceFailureSkipsPCC() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device failed"), .text("PCC must not be asked."))
        let harness = try await EngineHarness.make(
            providers: [apple], routing: .byTier(privateCloudCompute: .missingEntitlement))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.providerError("On-device failed")))
        #expect(apple.receivedPrompts == ["My diagnosis"])
    }
}
