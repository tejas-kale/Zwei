import Foundation
import Testing
import ZweiDomain
import ZweiEngine

@Suite struct ChatEngineTests {
    @Test func aSentMessageGetsAStreamedReplyNamingTheModel() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"], tokensPerSecond: 60)
        apple.script(.text("Hello from the fake on-device model, which streams this reply a few words at a time so the view can show it growing."))
        let harness = try await EngineHarness.make(providers: [apple], model: ModelID(provider: "apple", model: "on-device"))

        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.text == "Hello from the fake on-device model, which streams this reply a few words at a time so the view can show it growing.")
        #expect(reply.status == .complete)
        #expect(reply.author == ModelID(provider: "apple", model: "on-device"))
        // A view folding the events sees the reply grow, then settle with the whole text.
        let shown = harness.textAsShown(of: reply.id)
        #expect(shown.contains { !$0.isEmpty && $0 != reply.text })
        #expect(shown.allSatisfy { reply.text.hasPrefix($0) })
        #expect(shown.last == reply.text)
        let messages = try await harness.engine.messages(in: chat.id)
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.first?.text == "Hi")
        #expect(messages.first?.label == .p1)
        #expect(apple.receivedPrompts == ["Hi"])
    }

    @Test func theChatListIsNewestFirstAndFollowsRenamesAndDeletes() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Noted."))
        let harness = try await EngineHarness.make(providers: [apple], model: .appleOnDevice)
        let engine = harness.engine

        let first = try await engine.newChat()
        let second = try await engine.newChat()
        #expect(await engine.chats().map(\.id) == [second.id, first.id])

        // A new message moves its chat to the top, and the first message names an untitled chat.
        try await engine.send("Plan the trip to Pune\nwith details", label: .p1, in: first.id)
        _ = try await harness.settledReply(in: first.id)
        #expect(await engine.chats().map(\.id) == [first.id, second.id])
        #expect(await engine.chats().first?.title == "Plan the trip to Pune")

        try await engine.rename(second.id, to: "Recipes")
        #expect(await engine.chats().map(\.title) == ["Recipes", "Plan the trip to Pune"])

        try await engine.delete(first.id)
        #expect(await engine.chats().map(\.id) == [second.id])
        try await harness.waitFor(.chatDeleted(first.id))
        try await harness.waitFor(.chatListChanged(await engine.chats()))
        await #expect(throws: ChatEngineError.chatNotFound(first.id)) { try await engine.messages(in: first.id) }
    }

    @Test func chatsSurviveReopeningTheEngine() async throws {
        let store = InMemoryChatStore()
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Stored."))
        let first = try await EngineHarness.make(providers: [apple], model: .appleOnDevice, store: store)
        let chat = try await first.engine.newChat(title: "Keep me")
        try await first.engine.send("Remember this", label: .p2, in: chat.id)
        _ = try await first.settledReply(in: chat.id)
        try await first.engine.close()

        let second = try await EngineHarness.make(providers: [ScriptedProvider(id: "apple", models: ["on-device"])], model: .appleOnDevice, store: store)
        #expect(await second.engine.chats().map(\.title) == ["Keep me"])
        let messages = try await second.engine.messages(in: chat.id)
        #expect(messages.map(\.text) == ["Remember this", "Stored."])
        #expect(messages.first?.label == .p2)
        #expect(messages.last?.author == .appleOnDevice)
    }
}
