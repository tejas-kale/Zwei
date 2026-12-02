import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// A Forget wins over the Writer: any line citing a redacted entry is dropped at save (§2.6).
@Suite struct WriterForgetTests {
    @Test func theWriterDropsLinesCitingAnEntryForgottenInSource() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("test-mac"))
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        let kept = try source.append(.message("I run 10k on Sundays"))
        let forgotten = try source.append(.message("My therapist is Dr Weiss"))
        try source.append(.forgotten([forgotten.id]))

        // The Writer read the entry before Forget landed and still cites it.
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(
                "write_topic_note",
                ["title": "Life", "body": "- Runs 10k on Sundays [\(kept.id)].\n- Sees Dr Weiss [\(forgotten.id)]."]),
            .text("Done."))
        let writer = MemoryWriter(
            MemoryWriter.Configuration(source: source, notes: notes, cloud: cloud, providers: .scripted([gemini])))

        _ = await writer.runNow(reason: .manual)

        #expect(try notes.note(named: "Life")?.body == "- Runs 10k on Sundays [\(kept.id)].")
    }
}
