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
            providers: [], model: .openRouter(OpenRouterTests.sonnet),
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
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Private answer."))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice, auditLog: audit)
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
            providers: [plain], model: ModelID(provider: "openrouter", model: "m"), auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hi", label: .p0, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        #expect(try await audit.records().isEmpty)
    }

    @Test func recordsHoldNoContent() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("The answer is swordfish."))
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice, auditLog: audit)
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
