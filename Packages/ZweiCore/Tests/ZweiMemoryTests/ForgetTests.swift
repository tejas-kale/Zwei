import Foundation
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

/// Forget (§2.10–2.11, ADR 0001): a preview lists every redaction and every line removed, grouped by note; confirming
/// redacts the whole Source entries and removes every line in any note or Core resting on them.
@Suite struct ForgetTests {
    let device = DeviceID("test-mac")
    let date = Date(timeIntervalSince1970: 1_800_000_000)

    struct Fixture {
        let source: SourceStore
        let notes: MemoryNoteStore
    }

    func fixture() throws -> Fixture {
        let source = try SourceStore.open(at: nil, device: device)
        return Fixture(source: source, notes: MemoryNoteStore(cloud: InMemoryMemoryCloudDatabase(), source: source))
    }

    @Test func forgettingAChatEntryCascadesAcrossNotesAndCore() async throws {
        let f = try fixture()
        let move = try f.source.append(.message("I moved to Berlin, Prenzlauer Berg"))
        let reply = try f.source.append(
            NewEntry(kind: .reply, target: move.id, text: "Noted the move", status: .complete))
        let run = try f.source.append(.message("I run 10k on Sundays"))
        try await f.notes.save(
            TopicNote(
                id: "berlin-flat", title: "Berlin flat",
                body: "# Berlin flat\n- Lives in Prenzlauer Berg [\(move.id)].\n- Confirmed [\(reply.id)].",
                updatedAt: date))
        try await f.notes.save(
            TopicNote(
                id: "running", title: "Running",
                body: "- Runs 10k on Sundays [\(run.id)].\n- Runs near home in Berlin [\(move.id)] [\(run.id)].",
                updatedAt: date))
        try await f.notes.save(
            TopicNote(
                id: TopicNote.coreID, title: TopicNote.coreTitle, body: "- Lives in Berlin [\(move.id)].",
                updatedAt: date, isCore: true))

        let preview = try Forget.preview(.entry(move.id), source: f.source, notes: f.notes)

        // The message and the reply that answers it are redacted whole.
        #expect(preview.redactions.map(\.id) == [move.id, reply.id])
        #expect(preview.notes.map(\.title) == ["Core", "Berlin flat", "Running"])
        #expect(preview.notes.first { $0.noteID == "running" }?.removedLines == ["- Runs near home in Berlin."])
        #expect(preview.notes.first { $0.noteID == "berlin-flat" }?.disappears == true)
        #expect(preview.notes.first { $0.isCore }?.disappears == false)
        #expect(preview.affectsOtherNotes)
        #expect(preview.warning.contains("can't be undone"))

        let marker = try await Forget.confirm(preview, source: f.source, notes: f.notes)

        #expect(marker.kind == .forgotten)
        #expect(try f.source.entry(move.id)?.isForgotten == true)
        #expect(try f.source.entry(reply.id)?.isForgotten == true)
        #expect(try f.notes.note(named: "Berlin flat") == nil)
        #expect(try f.notes.note(named: "Running")?.body == "- Runs 10k on Sundays [\(run.id)].")
        // Core stays, even when left empty.
        #expect(try f.notes.core()?.body == "")
    }

    @Test func aHandEditedLineOutlivesItsOriginalButForgettingTheLineRedactsTheEdit() async throws {
        let f = try fixture()
        let original = try f.source.append(.message("Boiler rattled on 15 Nov"))
        let landlord = try f.source.append(.message("Landlord is Herr Schmidt"))
        let flat = TopicNote(
            id: "berlin-flat", title: "Berlin flat",
            body: "- Boiler rattled on 15 Nov [\(original.id)].\n- Landlord is Herr Schmidt [\(landlord.id)].",
            updatedAt: date)
        try await f.notes.save(flat)
        let edit = try await NoteHandEditor.editLine(
            in: flat, lineIndex: 0, newText: "- Boiler was replaced on 20 Nov.", source: f.source, notes: f.notes)

        let forgetOriginal = try Forget.preview(.entry(original.id), source: f.source, notes: f.notes)
        #expect(forgetOriginal.notes.isEmpty)
        try await Forget.confirm(forgetOriginal, source: f.source, notes: f.notes)
        #expect(try f.notes.note(named: "Berlin flat")?.body.contains("Boiler was replaced") == true)

        let forgetLine = try Forget.preview(
            .line(noteID: "berlin-flat", lineIndex: 0), source: f.source, notes: f.notes)
        #expect(forgetLine.redactions.map(\.id) == [edit.sourceEntry.id])
        #expect(!forgetLine.affectsOtherNotes)
        try await Forget.confirm(forgetLine, source: f.source, notes: f.notes)

        #expect(try f.source.entry(edit.sourceEntry.id)?.isForgotten == true)
        #expect(try f.notes.note(named: "Berlin flat")?.body == "- Landlord is Herr Schmidt [\(landlord.id)].")
    }

    @Test func forgettingAnItemCoversEveryVersionOfIt() async throws {
        let f = try fixture()
        func read(_ text: String) throws -> SourceEntry {
            let content = ItemContent.make(service: .gmail, serviceID: "msg-9", fullText: text)
            try f.source.saveItemContent(content)
            let call = try f.source.append(NewEntry(kind: .toolCall, text: "gmail_read_message"))
            return try f.source.append(
                NewEntry(
                    kind: .item, target: call.id, text: "Offer",
                    item: ItemPayload(
                        service: .gmail, kind: .email, serviceID: "msg-9", versionID: content.versionID,
                        title: "Offer", preview: text)))
        }
        let first = try read("Salary offer 90k")
        let second = try read("Salary offer 95k, revised")

        let preview = try Forget.preview(.entry(second.id), source: f.source, notes: f.notes)
        #expect(Set(preview.redactions.map(\.id)) == [first.id, second.id])
        try await Forget.confirm(preview, source: f.source, notes: f.notes)

        #expect(try f.source.itemContents(service: .gmail, serviceID: "msg-9").isEmpty)
        #expect(try f.source.search("salary", limit: 10).isEmpty)
    }

    @Test func forgettingANoteRedactsWhatItRestsOnAndCoreCannotBeForgottenAsANote() async throws {
        let f = try fixture()
        let fact = try f.source.append(.message("Allergic to penicillin"))
        try await f.notes.save(
            TopicNote(id: "health", title: "Health", body: "- Penicillin allergy [\(fact.id)].", updatedAt: date))

        let preview = try Forget.preview(.note("health"), source: f.source, notes: f.notes)
        #expect(preview.redactions.map(\.id) == [fact.id])
        #expect(preview.notes.map(\.disappears) == [true])
        try await Forget.confirm(preview, source: f.source, notes: f.notes)
        #expect(try f.notes.note(named: "Health") == nil)

        #expect(throws: ForgetError.coreCannotBeForgotten) {
            try Forget.preview(.note(TopicNote.coreID), source: f.source, notes: f.notes)
        }
    }
}
