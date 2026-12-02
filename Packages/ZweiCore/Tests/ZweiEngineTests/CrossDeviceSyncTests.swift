import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct CrossDeviceSyncTests {
    @Test func streamingReplyStaysLocalUntilTurnEndsAndBothDevicesCanRunTurnsAtOnce() async throws {
        let server = FakeSyncServer()
        let iPhone = DeviceID("iphone")
        let mac = DeviceID("mac")

        let phoneStore = try SourceStore.open(at: nil, device: iPhone)
        let macStore = try SourceStore.open(at: nil, device: mac)
        let phoneSync = SourceSync(source: phoneStore, engineFactory: server.engineFactory())
        let macSync = SourceSync(source: macStore, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await macSync.start()

        // Slow pacing so both devices stay mid-stream long enough to sync and verify.
        let phoneGemini = ScriptedProvider.gemini(tokensPerSecond: 18)
        let macGemini = ScriptedProvider.gemini(tokensPerSecond: 18)
        let phoneReplyText = "Here is a steady streamed answer coming from the iPhone Turn right now."
        let macReplyText = "Meanwhile the Mac is streaming its own independent reply at the same time."
        phoneGemini.script(.text(phoneReplyText))
        macGemini.script(.text(macReplyText), .text("Follow-up on Mac seeing everything."))

        let phone = try await EngineHarness.make(providers: [phoneGemini], source: phoneStore)
        let macHarness = try await EngineHarness.make(providers: [macGemini], source: macStore)

        // Both devices start Turns concurrently.
        let phoneMessage = try await phone.engine.send("Hello from iPhone")
        let macMessage = try await macHarness.engine.send("Hello from Mac")

        // Wait until both replies have started streaming deltas.
        try await phone.waitForStreaming()
        try await macHarness.waitForStreaming()

        // Sync while both replies are still streaming in flight.
        try await phoneSync.syncNow()
        try await macSync.syncNow()
        try await phoneSync.syncNow()

        let midStreamRecords = await server.records(inZone: SourceSyncSchema.zoneName)
        // Only the two user messages have synced; neither streaming reply is in Source or CloudKit yet.
        #expect(Set(midStreamRecords.map(\.id.name)) == [phoneMessage.id.description, macMessage.id.description])
        #expect(try phoneStore.newest(10).allSatisfy { $0.kind == .message })
        #expect(try macStore.newest(10).allSatisfy { $0.kind == .message })

        // Wait for both Turns to finish and write their replies to Source.
        let phoneReply = try await eventually(.seconds(15)) {
            try phoneStore.entries(targeting: phoneMessage.id).first { $0.kind == .reply }
        }
        let macReply = try await eventually(.seconds(15)) {
            try macStore.entries(targeting: macMessage.id).first { $0.kind == .reply }
        }
        #expect(phoneReply.text == phoneReplyText)
        #expect(macReply.text == macReplyText)

        // Sync both devices after both Turns end.
        try await phoneSync.syncNow()
        try await macSync.syncNow()
        try await phoneSync.syncNow()

        let settledRecords = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(settledRecords.count == 4)
        #expect(try phoneStore.newest(10) == (try macStore.newest(10)))
        #expect(try phoneStore.newest(10).count == 4)

        // A follow-up Turn on Mac sees iPhone's message and reply in its rebuilt working conversation.
        let followUp = try await macHarness.engine.send("What did we just say?")
        _ = try await eventually(.seconds(15)) {
            try macStore.entries(targeting: followUp.id).first { $0.kind == .reply }
        }
        let transcriptTexts = macGemini.requests.last?.transcript.map(\.text) ?? []
        #expect(transcriptTexts.contains("Hello from iPhone"))
        #expect(transcriptTexts.contains(phoneReplyText))

        try await phone.engine.close()
        try await macHarness.engine.close()
        await phoneSync.stop()
        await macSync.stop()
    }
}
