import Foundation
import Testing
import ZweiCloud
import ZweiDomain
import ZweiEngine

/// Two devices (two engines, each with its own local store and working state) sharing one fake iCloud private
/// database.
@Suite struct CloudSyncTests {
    let cloud = InMemoryCloudDatabase()

    @Test func aChatStartedOnThePhoneAppearsOnTheMac() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let mac = try await device()
        #expect(await mac.engine.chats().map(\.id) == [chat.id])
        #expect(await mac.engine.chats().first?.title == "My bike is blue")
        let messages = try await mac.engine.messages(in: chat.id)
        #expect(messages.map(\.text) == ["My bike is blue", "Noted: blue."])
        #expect(messages.map(\.label) == [.p1, nil])
        #expect(messages.map(\.author) == [nil, .appleOnDevice])
        #expect(messages.map(\.status) == [.complete, .complete])
    }

    @Test func theMacContinuesAPhoneChatWithItsWholeHistory() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let macModel = ScriptedProvider(id: "apple", models: ["on-device"])
        let mac = try await device(macModel, replies: [.text("Blue.")])
        try await mac.engine.send("What colour is my bike?", label: .p1, in: chat.id)
        _ = try await mac.settledReply(in: chat.id)

        // The Mac's own working state starts from the synced history; the phone's never left the phone.
        #expect(
            macModel.requests.last?.transcript.map(\.text)
                == ["My bike is blue", "Noted: blue.", "What colour is my bike?"])
    }

    @Test func anOpenMacPicksUpNewChatsRenamesAndDeletesWhenItRefreshes() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let mac = try await device()

        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        let reply = try await phone.settledReply(in: chat.id)
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().map(\.title) == ["My bike is blue"])
        // A view folding the Mac's events shows the phone's messages.
        try await mac.waitFor(.chatListChanged(await mac.engine.chats()))
        #expect(mac.textAsShown(of: reply.id).last == "Noted: blue.")

        try await phone.engine.rename(chat.id, to: "Bike")
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().map(\.title) == ["Bike"])

        try await phone.engine.delete(chat.id)
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().isEmpty)
        try await mac.waitFor(.chatDeleted(chat.id))
        #expect(await cloud.current.isEmpty)
    }

    @Test func aRenameOrDeleteOnTheMacReachesThePhone() async throws {
        let phone = try await device(replies: .text("Noted."))
        let first = try await phone.engine.newChat()
        try await phone.engine.send("Trip to Pune", label: .p1, in: first.id)
        _ = try await phone.settledReply(in: first.id)
        let second = try await phone.engine.newChat(title: "Recipes")

        let mac = try await device()
        try await mac.engine.rename(first.id, to: "Pune")
        try await mac.engine.delete(second.id)
        try await phone.engine.refresh()

        #expect(await phone.engine.chats().map(\.title) == ["Pune"])
        await #expect(throws: ChatEngineError.chatNotFound(second.id)) { try await phone.engine.messages(in: second.id) }
    }

    // MARK: Helpers

    /// A device: its own engine, local store and in-memory working state, syncing through the shared cloud.
    func device(replies: ScriptedReply...) async throws -> EngineHarness {
        try await device(ScriptedProvider(id: "apple", models: ["on-device"]), replies: replies)
    }

    func device(_ apple: ScriptedProvider, replies: [ScriptedReply] = []) async throws -> EngineHarness {
        for reply in replies { apple.script(reply) }
        return try await EngineHarness.make(
            providers: [apple], model: .appleOnDevice,
            store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud))
    }
}
