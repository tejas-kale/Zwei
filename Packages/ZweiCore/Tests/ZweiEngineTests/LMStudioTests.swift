import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Mac LM Studio step in P2 routing: on-device, then Mac (over OpenAI-compatible HTTP when reachable), then PCC,
/// then approval-gated OpenRouter.
@Suite struct LMStudioTests {
    static let macModel = "qwen2.5-14b-instruct"
    static let sonnet = OpenRouterTests.sonnet

    @Test func addressNormalisationAppendsSchemeAndV1() {
        #expect(LMStudio.normalizedBaseURL(from: "http://mac.ts.net:1234")?.absoluteString == "http://mac.ts.net:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "http://mac.ts.net:1234/v1")?.absoluteString == "http://mac.ts.net:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "http://mac.ts.net:1234/v1/")?.absoluteString == "http://mac.ts.net:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "127.0.0.1:1234", allowLoopback: true)?.absoluteString == "http://127.0.0.1:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "  https://mac.ts.net:1234  ")?.absoluteString == "https://mac.ts.net:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "") == nil)
        #expect(LMStudio.normalizedBaseURL(from: "   ") == nil)
    }

    @Test func addressNormalisationAllowsOnlyTailscaleAndMacOSLoopback() {
        // Tailscale MagicDNS hostnames
        #expect(LMStudio.normalizedBaseURL(from: "mac.ts.net:1234", allowLoopback: false)?.absoluteString == "http://mac.ts.net:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "https://my-mac.tail1234.ts.net:1234", allowLoopback: false)?.absoluteString == "https://my-mac.tail1234.ts.net:1234/v1")
        // Tailscale CGNAT IPv4 (100.64.0.0/10)
        #expect(LMStudio.normalizedBaseURL(from: "100.64.0.1:1234", allowLoopback: false)?.absoluteString == "http://100.64.0.1:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "100.100.10.5:1234", allowLoopback: false)?.absoluteString == "http://100.100.10.5:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "100.127.255.254:1234", allowLoopback: false)?.absoluteString == "http://100.127.255.254:1234/v1")
        // Tailscale IPv6 (fd7a:115c:a1e0::/48)
        #expect(LMStudio.normalizedBaseURL(from: "http://[fd7a:115c:a1e0::1]:1234", allowLoopback: false)?.absoluteString == "http://[fd7a:115c:a1e0::1]:1234/v1")

        // Loopback allowed on macOS (allowLoopback: true), rejected on iOS (allowLoopback: false)
        #expect(LMStudio.normalizedBaseURL(from: "localhost:1234", allowLoopback: true)?.absoluteString == "http://localhost:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "127.0.0.1:1234", allowLoopback: true)?.absoluteString == "http://127.0.0.1:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "http://[::1]:1234", allowLoopback: true)?.absoluteString == "http://[::1]:1234/v1")
        #expect(LMStudio.normalizedBaseURL(from: "localhost:1234", allowLoopback: false) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "127.0.0.1:1234", allowLoopback: false) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://[::1]:1234", allowLoopback: false) == nil)

        // Arbitrary public, LAN, and non-CGNAT hosts are always rejected
        #expect(LMStudio.normalizedBaseURL(from: "http://example.com:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://192.168.1.5:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://10.0.0.2:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://100.63.255.255:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://100.128.0.1:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://ts.net:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://evil-ts.net:1234", allowLoopback: true) == nil)
        #expect(LMStudio.normalizedBaseURL(from: "http://[fd00::1]:1234", allowLoopback: true) == nil)
    }

    @Test func p2OnDeviceFailureRoutesToReachableMacAndAuditsCall() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("The input exceeds the context window: 9000 tokens, limit 8192"))
        let mac = ScriptedLMStudio(reachability: .reachable)
        mac.script(.text("From Mac LM Studio.", tokensIn: 120, tokensOut: 45))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [apple],
            lmStudio: .scripted(mac, model: Self.macModel),
            auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Summarise my medical bill", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From Mac LM Studio.")
        #expect(reply.author == .lmStudio(Self.macModel))
        #expect(reply.author?.displayName == "\(Self.macModel) · Mac")
        #expect(apple.receivedPrompts == ["Summarise my medical bill"])
        #expect(mac.probeCount >= 1)
        #expect(mac.requests.count == 1)
        #expect(mac.requests.first?.url.absoluteString == "http://mac.ts.net:1234/v1/chat/completions")
        #expect(mac.requests.first?.model == Self.macModel)
        #expect(mac.requests.first?.prompt == "Summarise my medical bill")
        #expect(harness.events.contains(.macReachabilityChanged(.reachable)))

        let records = try await eventually(.seconds(5)) {
            let records = await audit.records()
            return records.count >= 2 ? records : nil
        }
        #expect(records.map(\.model) == [.appleOnDevice, .lmStudio(Self.macModel)])
        #expect(records.map(\.tier) == [.p2, .p2])
        #expect(records.last?.zeroRetention == true)
        #expect(records.last?.tokensIn == 120)
        #expect(records.last?.tokensOut == 45)
        #expect(records.last?.succeeded == true)
    }

    @Test func onDeviceSuccessNeverContactsMac() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Answered on-device."))
        let mac = ScriptedLMStudio(reachability: .reachable)
        mac.script(.text("Should not be called."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            lmStudio: .scripted(mac, model: Self.macModel))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Short sensitive note", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.author == .appleOnDevice)
        #expect(mac.probeCount == 0)
        #expect(mac.requests.isEmpty)
    }

    @Test func sleepingMacIsSkippedWithinProbeTimeoutAndFallsBackToPCC() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(
            .failure("The input exceeds the context window: 9000 tokens, limit 8192"),
            .text("From PCC after sleeping Mac."))
        let mac = ScriptedLMStudio(reachability: .stall(for: .seconds(10)))
        mac.script(.text("Never reached."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            lmStudio: .scripted(mac, model: Self.macModel, probeTimeout: .milliseconds(150)))
        let chat = try await harness.engine.newChat()

        let started = ContinuousClock.now
        try await harness.engine.send("Big sensitive email", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)
        let elapsed = ContinuousClock.now - started

        #expect(reply.status == .complete)
        #expect(reply.text == "From PCC after sleeping Mac.")
        #expect(reply.author == .applePrivateCloudCompute)
        #expect(elapsed < .seconds(3))
        #expect(mac.probeCount == 1)
        #expect(mac.requests.isEmpty)
        #expect(harness.events.contains(.macReachabilityChanged(.unreachable)))
    }

    @Test func unreachableMacIsSkippedAndFallsBackToPCC() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device unavailable"), .text("From PCC."))
        let mac = ScriptedLMStudio(reachability: .unreachable)
        let harness = try await EngineHarness.make(
            providers: [apple],
            lmStudio: .scripted(mac, model: Self.macModel))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Sensitive question", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "From PCC.")
        #expect(reply.author == .applePrivateCloudCompute)
        #expect(mac.requests.isEmpty)
    }

    @Test func stalledMacCompletionEscalatesToPCC() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device overflow"), .text("From PCC after Mac stall."))
        let mac = ScriptedLMStudio(reachability: .reachable)
        mac.script(.stall(for: .seconds(10)))
        let harness = try await EngineHarness.make(
            providers: [apple],
            lmStudio: .scripted(
                mac, model: Self.macModel,
                callTimeout: CallTimeout(idle: .milliseconds(200), total: .milliseconds(500))))
        let chat = try await harness.engine.newChat()

        let started = ContinuousClock.now
        try await harness.engine.send("Sensitive thread", label: .p2, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)
        let elapsed = ContinuousClock.now - started

        #expect(reply.status == .complete)
        #expect(reply.text == "From PCC after Mac stall.")
        #expect(reply.author == .applePrivateCloudCompute)
        #expect(elapsed < .seconds(3))
        #expect(mac.requests.count == 1)
        #expect(harness.events.contains(.macReachabilityChanged(.unreachable)))
    }

    @Test func withoutPCCP2TriesMacBeforeRequestingOpenRouterApproval() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("On-device overflow"))
        let mac = ScriptedLMStudio(reachability: .reachable)
        mac.script(.error(500, "Model crashed"))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("From OpenRouter after approval."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]),
            lmStudio: .scripted(mac, model: Self.macModel))
        try await harness.engine.setOpenRouterKey("sk-or-secret-key")
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Tax return details", label: .p2, in: chat.id)
        let approval = try await harness.approvalRequest(in: chat.id)
        #expect(approval.model == .openRouter(Self.sonnet))
        #expect(mac.requests.count == 1)
        #expect(mac.requests.first?.apiKey != "sk-or-secret-key")
        #expect(openRouter.requests.isEmpty)

        try await harness.engine.approve(approval.id)
        let reply = try await harness.settledReply(in: chat.id)
        #expect(reply.status == .complete)
        #expect(reply.author == .openRouter(Self.sonnet))
        #expect(openRouter.requests.first?.apiKey == "sk-or-secret-key")
    }

    @Test func macReachabilityCheckAndSetupGapReflectConfiguration() async throws {
        let harness = try await EngineHarness.make(providers: [ScriptedProvider.apple()])
        #expect(harness.engine.missingSetup.contains(.macModelNotConfigured))
        #expect(await harness.engine.checkMacReachability() == .notConfigured)

        let mac = ScriptedLMStudio(reachability: .reachable)
        try await harness.engine.configureLMStudio(.scripted(mac, model: Self.macModel))
        #expect(!harness.engine.missingSetup.contains(.macModelNotConfigured))
        try await harness.waitFor(.macReachabilityChanged(.reachable))

        mac.setReachability(.unreachable)
        #expect(await harness.engine.checkMacReachability() == .unreachable)
        try await harness.waitFor(.macReachabilityChanged(.unreachable))

        try await harness.engine.configureLMStudio(nil)
        #expect(harness.engine.missingSetup.contains(.macModelNotConfigured))
        try await harness.waitFor(.macReachabilityChanged(.notConfigured))
    }

    @Test func validatedBaseURLReportsSpecificErrors() {
        #expect(throws: LMStudioError.emptyAddress) {
            try LMStudio.validatedBaseURL(from: "   ")
        }
        #expect(throws: LMStudioError.hostNotAllowed("192.168.1.5")) {
            try LMStudio.validatedBaseURL(from: "http://192.168.1.5:1234", allowLoopback: true)
        }
        #expect(throws: LMStudioError.hostNotAllowed("127.0.0.1")) {
            try LMStudio.validatedBaseURL(from: "http://127.0.0.1:1234", allowLoopback: false)
        }
        let url = try? LMStudio.validatedBaseURL(from: "127.0.0.1:1234", allowLoopback: true)
        #expect(url?.absoluteString == "http://127.0.0.1:1234/v1")
    }

    @Test func fetchModelsAndProbeDiagnosticsReflectServerResponse() async throws {
        let mac = ScriptedLMStudio(
            reachability: .reachable,
            models: ["qwen2.5-14b-instruct", "llama-3.3-70b-instruct", "qwen2.5-14b-instruct"])
        let client = LMStudio.scripted(mac, model: Self.macModel)

        let models = try await client.fetchModels()
        #expect(models == ["qwen2.5-14b-instruct", "llama-3.3-70b-instruct"])

        let ok = await client.probeWithDiagnostics()
        #expect(ok.reachability == .reachable)
        #expect(ok.detail == nil)

        mac.setReachability(.unreachable)
        let failed = await client.probeWithDiagnostics()
        #expect(failed.reachability == .unreachable)
        #expect(failed.detail?.contains("503") == true)

        await #expect(throws: LMStudioError.httpError(503)) {
            _ = try await client.fetchModels()
        }
    }
}
