import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// The engine's on-disk working state: the kit's SQLite store, one engine per file.
@Suite struct WorkingStateTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-engine-\(UUID().uuidString)")

    @Test func onlyOneEngineMayOpenAWorkingStateFile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("working.sqlite")

        let first = try await EngineHarness.make(
            providers: [Self.apple()], workingState: .sqlite(url))
        await #expect(throws: ChatEngineError.workingStateInUse(url)) {
            _ = try await EngineHarness.make(providers: [Self.apple()], workingState: .sqlite(url))
        }
        try await first.engine.close()

        // Closing frees the file for the next engine.
        let reopened = try await EngineHarness.make(
            providers: [Self.apple()], workingState: .sqlite(url))
        try await reopened.engine.close()
    }

    static func apple(replies: ScriptedReply...) -> ScriptedProvider {
        let provider = ScriptedProvider.apple()
        for reply in replies { provider.script(reply) }
        return provider
    }
}
