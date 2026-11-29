import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Setup status (`missingSetup`) and actual routing behaviour when pieces are missing (story 74).
@Suite struct SetupStatusTests {
    static let sonnet = OpenRouterTests.sonnet
    static let macModel = "qwen2.5-14b-instruct"

    @Test func reportsAllFiveGapsWithTitlesAndFallbacksWhenNothingIsSetUp() async throws {
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: OpenRouter(models: [Self.sonnet]),
            openRouterKey: nil,
            lmStudio: nil,
            connections: ChatEngine.ConnectionStatus(gmailConnected: false, xConnected: false))

        let gaps = harness.engine.missingSetup
        #expect(
            gaps == [
                .privateCloudComputeNotEntitled,
                .macModelNotConfigured,
                .openRouterKeyMissing,
                .gmailNotConnected,
                .xNotConnected,
            ])
        for gap in gaps {
            #expect(!gap.title.isEmpty)
            #expect(!gap.fallback.isEmpty)
        }
        #expect(SetupGap.privateCloudComputeNotEntitled.fallback.localizedCaseInsensitiveContains("OpenRouter"))
        #expect(SetupGap.macModelNotConfigured.fallback.localizedCaseInsensitiveContains("Private Cloud Compute"))
        #expect(SetupGap.openRouterKeyMissing.fallback.localizedCaseInsensitiveContains("Private Cloud Compute"))
        #expect(SetupGap.gmailNotConnected.fallback.localizedCaseInsensitiveContains("Gmail"))
        #expect(SetupGap.xNotConnected.fallback.localizedCaseInsensitiveContains("X"))
    }

    @Test func missingSetupUpdatesDynamicallyAsPiecesAreConfiguredAndRemoved() async throws {
        let openRouter = ScriptedOpenRouter()
        let mac = ScriptedLMStudio(reachability: .reachable)
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            openRouterKey: nil,
            lmStudio: nil,
            connections: ChatEngine.ConnectionStatus(gmailConnected: false, xConnected: false))

        #expect(
            harness.engine.missingSetup == [
                .macModelNotConfigured, .openRouterKeyMissing, .gmailNotConnected, .xNotConnected,
            ])

        try await harness.engine.setOpenRouterKey("sk-or-live")
        #expect(!harness.engine.missingSetup.contains(.openRouterKeyMissing))
        try await harness.waitFor(
            .setupStatusChanged([.macModelNotConfigured, .gmailNotConnected, .xNotConnected]))

        try await harness.engine.configureLMStudio(.scripted(mac, model: Self.macModel))
        #expect(!harness.engine.missingSetup.contains(.macModelNotConfigured))
        try await harness.waitFor(.setupStatusChanged([.gmailNotConnected, .xNotConnected]))

        await harness.engine.updateConnections(ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))
        #expect(harness.engine.missingSetup.isEmpty)
        try await harness.waitFor(.setupStatusChanged([]))

        // Removing the key brings the gap back.
        try await harness.engine.setOpenRouterKey(nil)
        #expect(harness.engine.missingSetup == [.openRouterKeyMissing])
        try await harness.waitFor(.setupStatusChanged([.openRouterKeyMissing]))
    }

    @Test func withoutPCCEntitlementP0AndP1RouteToOpenRouterAndP2UsesOnDeviceMacThenApprovedOpenRouter() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device overflow"))
        let mac = ScriptedLMStudio(reachability: .reachable)
        mac.script(.error(500, "LM Studio crashed"))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("P1 from OpenRouter."), .text("P2 from OpenRouter after approval."))

        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            lmStudio: .scripted(mac, model: Self.macModel),
            connections: ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))

        #expect(harness.engine.missingSetup == [.privateCloudComputeNotEntitled])

        // P1 goes directly to OpenRouter without touching Apple PCC.
        let p1Chat = try await harness.engine.newChat()
        try await harness.engine.send("Hello P1", label: .p1, in: p1Chat.id)
        let p1Reply = try await harness.settledReply(in: p1Chat.id)
        #expect(p1Reply.status == .complete)
        #expect(p1Reply.author == .openRouter(Self.sonnet))
        #expect(apple.requests.isEmpty)

        // P2 goes on-device -> Mac -> approval-gated OpenRouter (skipping PCC).
        let p2Chat = try await harness.engine.newChat()
        try await harness.engine.send("Sensitive P2", label: .p2, in: p2Chat.id)
        let approval = try await harness.approvalRequest(in: p2Chat.id)
        #expect(approval.model == .openRouter(Self.sonnet))
        #expect(apple.receivedPrompts == ["Sensitive P2"])
        #expect(mac.requests.count == 1)

        try await harness.engine.approve(approval.id)
        let p2Reply = try await harness.settledReply(in: p2Chat.id)
        #expect(p2Reply.status == .complete)
        #expect(p2Reply.author == .openRouter(Self.sonnet))
    }

    @Test func withoutMacConfiguredP2SkipsMacToPCCOrApprovalGatedOpenRouter() async throws {
        // Case A: PCC entitled -> on-device failure goes to PCC.
        let appleA = ScriptedProvider.apple()
        appleA.script(.failure("On-device overflow"), .text("Answered by PCC."))
        let openRouterA = ScriptedOpenRouter()
        let harnessA = try await EngineHarness.make(
            providers: [appleA],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(openRouterA, models: [Self.sonnet]),
            lmStudio: nil,
            connections: ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))

        #expect(harnessA.engine.missingSetup == [.macModelNotConfigured])
        let chatA = try await harnessA.engine.newChat()
        try await harnessA.engine.send("Sensitive note", label: .p2, in: chatA.id)
        let replyA = try await harnessA.settledReply(in: chatA.id)
        #expect(replyA.status == .complete)
        #expect(replyA.author == .applePrivateCloudCompute)
        #expect(openRouterA.requests.isEmpty)

        // Case B: PCC also missing -> on-device failure goes straight to approval-gated OpenRouter.
        let appleB = ScriptedProvider.apple()
        appleB.script(.failure("On-device overflow"))
        let openRouterB = ScriptedOpenRouter()
        openRouterB.script(.text("Approved OpenRouter answer."))
        let harnessB = try await EngineHarness.make(
            providers: [appleB],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouterB, models: [Self.sonnet]),
            lmStudio: nil,
            connections: ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))

        #expect(harnessB.engine.missingSetup == [.privateCloudComputeNotEntitled, .macModelNotConfigured])
        let chatB = try await harnessB.engine.newChat()
        try await harnessB.engine.send("Sensitive note", label: .p2, in: chatB.id)
        let approval = try await harnessB.approvalRequest(in: chatB.id)
        #expect(approval.model == .openRouter(Self.sonnet))
        try await harnessB.engine.approve(approval.id)
        let replyB = try await harnessB.settledReply(in: chatB.id)
        #expect(replyB.status == .complete)
        #expect(replyB.author == .openRouter(Self.sonnet))
    }

    @Test func withoutOpenRouterKeyP0AndP1UsePCCAndFailCleanlyWithoutKey() async throws {
        // With PCC entitled: P1 answers on PCC; if PCC fails, ends cleanly with PCC's error (never calls OpenRouter).
        let apple = ScriptedProvider.apple()
        apple.script(.text("From PCC."), .failure("Private Cloud Compute quota limit reached"))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("Must not be called without key."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            openRouterKey: nil,
            lmStudio: .scripted(ScriptedLMStudio(), model: Self.macModel),
            connections: ChatEngine.ConnectionStatus(gmailConnected: true, xConnected: true))

        #expect(harness.engine.missingSetup == [.openRouterKeyMissing])

        let chat = try await harness.engine.newChat()
        try await harness.engine.send("First", label: .p1, in: chat.id)
        let first = try await harness.settledReply(number: 1, in: chat.id)
        #expect(first.status == .complete)
        #expect(first.author == .applePrivateCloudCompute)

        try await harness.engine.send("Second", label: .p1, in: chat.id)
        let second = try await harness.settledReply(number: 2, in: chat.id)
        #expect(second.status == .failed(.providerError("Private Cloud Compute quota limit reached")))
        #expect(openRouter.requests.isEmpty)

        // Without PCC either: P1 fails cleanly with noModelAvailable.
        let harnessNoPCC = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            openRouterKey: nil)
        let chatNoPCC = try await harnessNoPCC.engine.newChat()
        try await harnessNoPCC.engine.send("Hello", label: .p1, in: chatNoPCC.id)
        let replyNoPCC = try await harnessNoPCC.settledReply(in: chatNoPCC.id)
        #expect(replyNoPCC.status == .failed(.noModelAvailable))
        #expect(openRouter.requests.isEmpty)
    }

    @Test func withoutOpenRouterKeyP2WorksOnLocalAndPCCAndFailsCleanlyWithoutPromptingApproval() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device overflow"), .failure("PCC unavailable"))
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            openRouterKey: nil)

        let chat = try await harness.engine.newChat()
        try await harness.engine.send("My medical notes", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .failed(.providerError("PCC unavailable")))
        #expect(openRouter.requests.isEmpty)
        #expect(await harness.engine.pendingApprovals().isEmpty)
    }

    @Test func missingGmailAndXConnectionsAreReportedWithoutBreakingNormalChatRouting() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Normal P1 reply."), .text("Normal P2 reply."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(ScriptedOpenRouter(), models: [Self.sonnet]),
            lmStudio: .scripted(ScriptedLMStudio(), model: Self.macModel),
            connections: ChatEngine.ConnectionStatus(gmailConnected: false, xConnected: false))

        #expect(harness.engine.missingSetup == [.gmailNotConnected, .xNotConnected])

        let p1Chat = try await harness.engine.newChat()
        try await harness.engine.send("What is 2+2?", label: .p1, in: p1Chat.id)
        let p1Reply = try await harness.settledReply(in: p1Chat.id)
        #expect(p1Reply.status == .complete)
        #expect(p1Reply.author == .applePrivateCloudCompute)

        let p2Chat = try await harness.engine.newChat()
        try await harness.engine.send("Private thought", label: .p2, in: p2Chat.id)
        let p2Reply = try await harness.settledReply(in: p2Chat.id)
        #expect(p2Reply.status == .complete)
        #expect(p2Reply.author == .appleOnDevice)
    }
}
