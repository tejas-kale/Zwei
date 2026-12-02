import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

/// The per-device Zwei file: Source and the kit's working state side by side, one runner per file.
@Suite struct WorkingStateTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-engine-\(UUID().uuidString)")
    var url: URL { directory.appendingPathComponent("Zwei.sqlite") }

    func source() throws -> SourceStore {
        try SourceStore.open(at: url, device: EngineHarness.device)
    }

    @Test func aReopenedEngineContinuesTheChatWithItsHistory() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let first = try await EngineHarness.make(
            providers: [Self.gemini(replies: .text("Noted: blue."))], source: try source())
        try await first.engine.send("My bike is blue")
        _ = try await first.settledReply()
        try await first.engine.close()

        let gemini = Self.gemini(replies: .text("Blue."))
        let second = try await EngineHarness.make(providers: [gemini], source: try source())
        try await second.engine.send("What colour is my bike?")
        _ = try await second.settledReply()

        #expect(
            gemini.requests.last?.transcript.map(\.text) == ["My bike is blue", "Noted: blue.", "What colour is my bike?"])
        #expect(try second.chat().map(\.text) == ["My bike is blue", "Noted: blue.", "What colour is my bike?", "Blue."])
        try await second.engine.close()
    }

    @Test func aLostWorkingStateIsRebuiltFromSource() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let first = try await EngineHarness.make(
            providers: [Self.gemini(replies: .text("Noted: blue."))], source: try source())
        try await first.engine.send("My bike is blue")
        _ = try await first.settledReply()
        try await first.engine.close()

        // Source moves to a fresh file (as after Forget, or a new device): the kit has nothing.
        let fresh = try SourceStore.open(at: nil, device: EngineHarness.device)
        for entry in try source().newest(10) { try fresh.insert(entry) }
        let gemini = Self.gemini(replies: .text("Blue."))
        let second = try await EngineHarness.make(providers: [gemini], source: fresh)
        try await second.engine.send("What colour is my bike?")
        _ = try await second.settledReply()

        #expect(
            gemini.requests.last?.transcript.map(\.text) == ["My bike is blue", "Noted: blue.", "What colour is my bike?"])
    }

    @Test func onlyOneEngineMayOpenAZweiFile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let first = try await EngineHarness.make(providers: [Self.gemini()], source: try source())
        await #expect(throws: TurnError.workingStateInUse(url)) {
            _ = try await EngineHarness.make(providers: [Self.gemini()], source: try source())
        }
        try await first.engine.close()

        // Closing frees the file for the next engine.
        let reopened = try await EngineHarness.make(providers: [Self.gemini()], source: try source())
        try await reopened.engine.close()
    }

    static func gemini(replies: ScriptedReply...) -> ScriptedProvider {
        let provider = ScriptedProvider.gemini()
        for reply in replies { provider.script(reply) }
        return provider
    }
}
