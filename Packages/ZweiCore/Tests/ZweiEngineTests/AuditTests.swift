import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Every model call the engine makes lands in the audit log, with no content.
@Suite struct AuditTests {
    @Test func everyCallIsRecordedIncludingFallbacks() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.rateLimited, .text("Second model here.", tokensIn: 42, tokensOut: 7))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet, OpenRouterTests.gpt]), auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My secret plan", label: .p1, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        let records = try await eventually(.seconds(5)) {
            let records = try await audit.records()
            return records.count >= 2 ? records : nil
        }
        #expect(records.count == 2)
        #expect(records.map(\.model) == [.openRouter(OpenRouterTests.sonnet), .openRouter(OpenRouterTests.gpt)])
        #expect(records.map(\.succeeded) == [false, true])
        #expect(records.map(\.tier) == [.p1, .p1])
        #expect(records.map(\.kind) == [.chat, .chat])
        #expect(records.map(\.zeroRetention) == [true, true])
        #expect(records.last?.tokensIn == 42)
        #expect(records.last?.tokensOut == 7)
    }

    @Test func appleCallsAreRecordedWithTheMessagesTier() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Private answer."))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(providers: [apple], auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Something sensitive", label: .p2, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        let record = try await eventually(.seconds(5)) { try await audit.records().first }
        #expect(record.model == .appleOnDevice)
        #expect(record.tier == .p2)
        #expect(record.kind == .chat)
        #expect(record.zeroRetention)
        #expect(record.succeeded)
    }

    @Test func aRefusedCallReachesNoModelAndIsNotRecorded() async throws {
        let plain = ScriptedProvider(id: "openrouter", models: ["m"])
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [plain], routing: .pinned(ModelID(provider: "openrouter", model: "m")), auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        #expect(try await audit.records().isEmpty)
    }

    @Test func classifierCallsAreRecordedWithoutTextOrTokens() async throws {
        let apple = ScriptedProvider.apple()
        let audit = InMemoryAuditLog()
        let classifier = FakeClassifier(.label(.p1, confidence: 0.9), .failure)
        let reported = CallRecorder()
        let harness = try await EngineHarness.make(
            providers: [apple],
            labelling: Labelling(classifier: classifier, report: { reported.record($0) }), auditLog: audit)
        let chat = try await harness.engine.newChat()

        _ = await harness.engine.labelDraft("Dinner with Sam on Friday", in: chat.id)
        _ = await harness.engine.labelDraft("Dinner with Sam on Friday at eight", in: chat.id)

        let records = try await audit.records()
        #expect(records.map(\.kind) == [.classify, .classify])
        #expect(records.map(\.model) == [classifier.model, classifier.model])
        // A failed classification counts as P2, as the draft does.
        #expect(records.map(\.tier) == [.p1, .p2])
        #expect(records.map(\.succeeded) == [true, false])
        #expect(records.map(\.tokensIn) == [0, 0])
        #expect(records.map(\.tokensOut) == [0, 0])
        // The configured report still hears about every call.
        #expect(reported.recorded.count == 2)
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        #expect(!encoded.contains("Dinner"))
    }

    @Test func lowConfidenceClassifierFailClosedIsAuditedAsP2() async throws {
        let apple = ScriptedProvider.apple()
        let audit = InMemoryAuditLog()
        let classifier = FakeClassifier(.label(.p1, confidence: 0.4))
        let harness = try await EngineHarness.make(
            providers: [apple],
            labelling: Labelling(classifier: classifier), auditLog: audit)
        let chat = try await harness.engine.newChat()

        let draft = await harness.engine.labelDraft("Lunch plans", in: chat.id)
        #expect(draft?.label == .p2)

        let records = await audit.records()
        #expect(records.count == 1)
        #expect(records.first?.kind == .classify)
        #expect(records.first?.tier == .p2)
        #expect(records.first?.succeeded == false)
    }

    @Test func recordsHoldNoContent() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("The answer is swordfish."))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(providers: [apple], auditLog: audit)
        let chat = try await harness.engine.newChat(title: "Passwords")

        try await harness.engine.send("What is the password?", label: .p2, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        let records = try await eventually(.seconds(5)) {
            let records = try await audit.records()
            return records.isEmpty ? nil : records
        }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(records)) as? [[String: Any]] ?? []
        #expect(
            Set(json.flatMap(\.keys))
                == ["id", "time", "tier", "kind", "model", "zeroRetention", "tokensIn", "tokensOut", "succeeded"])
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for content in ["password", "swordfish", "Passwords", chat.id.rawValue] {
            #expect(!encoded.localizedCaseInsensitiveContains(content))
        }
    }
}
