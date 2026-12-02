import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

/// After Forget each device deletes its kit conversation rows and rebuilds from the redacted Source (ADR 0002).
@Suite struct ForgetRebuildTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-forget-\(UUID().uuidString)")
    var url: URL { directory.appendingPathComponent("Zwei.sqlite") }

    @Test func theNextTurnAfterForgetRunsOnARebuiltConversationWithoutTheForgottenEntries() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = try SourceStore.open(at: url, device: EngineHarness.device)
        let gemini = WorkingStateTests.gemini(
            replies: .text("Noted the narwhal code."), .text("Blue."), .text("I don't know."))
        let harness = try await EngineHarness.make(providers: [gemini], source: source)

        let secret = try await harness.engine.send("My door code is narwhal-4721")
        let secretReply = try await harness.settledReply()
        try await harness.engine.send("My bike is blue")
        _ = try await harness.settledReply(number: 2)

        try source.append(.forgotten([secret.id, secretReply.id]))
        try await harness.engine.send("What is my door code?")
        _ = try await harness.settledReply(number: 3)

        #expect(
            gemini.requests.last?.transcript.map(\.text)
                == ["My bike is blue", "Blue.", "What is my door code?"])
        try await harness.engine.close()
        source.close()

        // Neither Source nor the kit's old conversation rows keep the forgotten text anywhere in the Zwei file.
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data("narwhal".utf8)) == nil, "found in \(file.lastPathComponent)")
        }
    }
}
