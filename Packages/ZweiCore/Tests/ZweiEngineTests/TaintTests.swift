import Foundation
import Testing
import ZweiCloud
import ZweiDomain
import ZweiEngine

/// Chat taint: a chat's tier is the highest of everything in it, it only rises, and it is stored (and synced) with
/// the chat.
@Suite struct TaintTests {
    static let sonnet = OpenRouterTests.sonnet

    @Test func aNewChatStartsAtP1() async throws {
        let harness = try await EngineHarness.make(providers: [ScriptedProvider.apple()])
        let chat = try await harness.engine.newChat()
        #expect(chat.tier == .p1)
        #expect(await harness.engine.chats().map(\.tier) == [.p1])
    }

    @Test func aP2MessageMakesEveryLaterTurnP2() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Private answer."), .text("Still on-device."))
        let openRouter = ScriptedOpenRouter()
        let store = InMemoryChatStore()
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [apple], store: store, openRouter: .scripted(openRouter, models: [Self.sonnet]), auditLog: audit)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)
        try await harness.engine.send("What's the weather like?", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 2, in: chat.id)

        #expect(reply.author == .appleOnDevice)
        #expect(openRouter.requests.isEmpty)
        try await harness.waitFor(.chatTierRaised(chat.id, .p2))
        #expect(await harness.engine.chats().first?.tier == .p2)
        #expect(try await store.loadChats().first?.summary.tier == .p2)
        let records = try await eventually(.seconds(5)) {
            let records = try await audit.records()
            return records.count >= 2 ? records : nil
        }
        // The P1 message went out as part of a P2 chat.
        #expect(records.map(\.tier) == [.p2, .p2])
    }

    @Test func aP1ChatStaysP1() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.text("Hi."))
        let harness = try await EngineHarness.make(providers: [apple])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Hello", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.author == .applePrivateCloudCompute)
        #expect(await harness.engine.chats().first?.tier == .p1)
        #expect(!harness.events.contains { if case .chatTierRaised = $0 { true } else { false } })
    }

    @Test func taintSurvivesReopeningTheEngine() async throws {
        let store = InMemoryChatStore()
        let first = try await EngineHarness.make(providers: [ScriptedProvider.apple()], store: store)
        let chat = try await first.engine.newChat()
        try await first.engine.send("My IBAN", label: .p2, in: chat.id)
        _ = try await first.settledReply(in: chat.id)
        try await first.engine.close()

        let apple = ScriptedProvider.apple()
        apple.script(.text("On-device."))
        let second = try await EngineHarness.make(providers: [apple], store: store)
        #expect(await second.engine.chats().first?.tier == .p2)
        try await second.engine.send("Anything else?", label: .p1, in: chat.id)
        #expect(try await second.settledReply(number: 1, in: chat.id).author == .appleOnDevice)
    }

    /// Nothing that reaches the engine from the store (a stale copy, another device's older record) lowers a
    /// chat's tier.
    @Test func aLowerTierFromTheStoreNeverLowersTheChat() async throws {
        let store = InMemoryChatStore()
        let apple = ScriptedProvider.apple()
        apple.script(.text("Private."), .text("Still private."))
        let harness = try await EngineHarness.make(providers: [apple], store: store)
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("My diagnosis", label: .p2, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        var stale = try #require(try await store.loadChats().first)
        stale.summary = ChatSummary(
            id: chat.id, title: "Renamed elsewhere", createdAt: chat.createdAt, updatedAt: Date(), tier: .p1)
        stale.messages = stale.messages.map { message in
            var message = message
            if message.role == .user { message.label = .p1 }
            return message
        }
        await store.save(stale)
        try await harness.engine.refresh()

        #expect(await harness.engine.chats().first?.title == "Renamed elsewhere")
        #expect(await harness.engine.chats().first?.tier == .p2)
        try await harness.engine.send("And now?", label: .p1, in: chat.id)
        #expect(try await harness.settledReply(number: 2, in: chat.id).author == .appleOnDevice)
    }

    @Test func aChatsTierSyncsAsAPlainFieldAndNeverFallsOnTheOtherDevice() async throws {
        let cloud = InMemoryCloudDatabase()
        let phone = try await EngineHarness.make(
            providers: [ScriptedProvider.apple()], store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My diagnosis", label: .p2, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let record = await cloud.current.first { $0.id == ChatRecords.id(of: chat.id) }
        #expect(record?[plain: .tier]?.string == "P2")

        let macStore = SyncedChatStore(local: InMemoryChatStore(), cloud: cloud)
        let mac = try await EngineHarness.make(providers: [ScriptedProvider.apple()], store: macStore)
        #expect(await mac.engine.chats().first?.tier == .p2)

        // An older device writes the chat back without a tier (or with a lower one): the Mac keeps P2.
        var lowered = try #require(record)
        lowered[plain: .tier] = .string("P1")
        lowered[plain: .updatedAt] = .date(Date().addingTimeInterval(60))
        try await cloud.modify(saving: [lowered], deleting: [])
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().first?.tier == .p2)
        #expect(try await macStore.loadChats().first?.summary.tier == .p2)
    }
}
