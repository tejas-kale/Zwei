import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct WriteInstructionTests {
    @Test(arguments: ["Do not archive m-123", "Don't archive m-123", "Should I archive m-123?",
                      "If Anna replies, archive m-123", "Archive m-12, but not m-123"])
    func deniedOrConditionalInstructionsCannotExecuteWrites(message: String) async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("phone"))
        let gmail = FakeGmailWriteClient(labelsByMessage: ["m-123": ["INBOX"]])
        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("gmail_archive_message", ["message_id": "m-123"]), .text("A Proposal is needed."))
        let runner = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([gemini]), writeRegistry: WriteToolRegistry(gmail: gmail)))
        _ = try await runner.send(message)
        _ = try await eventually(.seconds(10)) {
            try source.newest(20).last { $0.kind == .reply }
        }
        _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        #expect(gmail.labels(for: "m-123").contains("INBOX"))
        #expect(try source.newest(30).contains { $0.kind == .proposal })
        #expect(try !source.newest(30).contains { $0.kind == .writeResult })
        try await runner.close()
    }
}
