import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// The engine's on-disk working state: the kit's SQLite store, one engine per file.
@Suite struct WorkingStateTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-engine-\(UUID().uuidString)")

    @Test func aReopenedEngineContinuesTheChatWithItsHistory() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = JSONFileChatStore(directory: directory.appendingPathComponent("chats"))
        let working = ChatEngine.Configuration.WorkingState.sqlite(directory.appendingPathComponent("working.sqlite"))

        let first = try await EngineHarness.make(
            providers: [Self.apple(replies: .text("Noted: blue."))], model: .appleOnDevice, store: store,
            workingState: working)
        let chat = try await first.engine.newChat()
        try await first.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await first.settledReply(in: chat.id)
        try await first.engine.close()

        let apple = Self.apple(replies: .text("Blue."))
        let second = try await EngineHarness.make(
            providers: [apple], model: .appleOnDevice, store: store, workingState: working)
        try await second.engine.send("What colour is my bike?", label: .p1, in: chat.id)
        _ = try await second.settledReply(in: chat.id)

        #expect(
            apple.requests.last?.transcript.map(\.text) == ["My bike is blue", "Noted: blue.", "What colour is my bike?"])
        try await second.engine.close()
    }

    @Test func onlyOneEngineMayOpenAWorkingStateFile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("working.sqlite")

        let first = try await EngineHarness.make(
            providers: [Self.apple()], model: .appleOnDevice, workingState: .sqlite(url))
        await #expect(throws: ChatEngineError.workingStateInUse(url)) {
            _ = try await EngineHarness.make(providers: [Self.apple()], model: .appleOnDevice, workingState: .sqlite(url))
        }
        try await first.engine.close()

        // Closing frees the file for the next engine.
        let reopened = try await EngineHarness.make(
            providers: [Self.apple()], model: .appleOnDevice, workingState: .sqlite(url))
        try await reopened.engine.close()
    }

    static func apple(replies: ScriptedReply...) -> ScriptedProvider {
        let provider = ScriptedProvider(id: "apple", models: ["on-device"])
        for reply in replies { provider.script(reply) }
        return provider
    }
}
