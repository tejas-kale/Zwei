import Foundation
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

@Suite struct LibraryNoteTests {
    let mac = DeviceID("test-mac")
    let iphone = DeviceID("test-iphone")

    @Test func strippingCitationsRemovesARunOfCitationsWithItsSeparators() {
        let a = "11111111-1111-1111-1111-111111111111"
        let b = "22222222-2222-2222-2222-222222222222"
        #expect(NoteDocument.strippingCitations(from: "- Rent is €987 [\(a)], [\(b)].") == "- Rent is €987.")
        #expect(NoteDocument.strippingCitations(from: "- Rent is €987 [\(a), \(b)], paid monthly.")
            == "- Rent is €987, paid monthly.")
        #expect(NoteDocument.strippingCitations(from: "- Rent [\(a)][\(b)] is due") == "- Rent is due")
    }

    @Test func noteDocumentParsesHeaderMetadataNumberedCitationsWikiLinksAndHandEdits() throws {
        let source = try SourceStore.open(at: nil, device: mac)
        let e1 = try source.append(.message("Moved to Berlin in November"))
        let e2 = try source.append(.reply(to: e1.id, text: "Noted your move to Berlin"))
        let editEntry = try source.append(.handEdit("- Boiler replaced in December."))

        let flat = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: """
                # Berlin flat
                - Moved in November [\(e1.id)].
                - Confirmed by Zwei [\(e2.id)] [\(e1.id)].
                - Boiler replaced in December. [\(editEntry.id)]
                - Near [[Running]] trails and [[Unknown Place]].
                """,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let running = TopicNote(
            id: "running",
            title: "Running",
            body: "- Trains near [[Berlin flat]] [\(e1.id)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
        let store = InMemoryNoteStore(notes: [flat, running])
        let links = try LinksView.rebuild(from: store)

        let doc = NoteDocument.parse(note: flat, links: links) { id in
            try? source.entry(id)
        }

        // Header metadata: update time, line count, messages it rests on, and backlinks.
        #expect(doc.note.updatedAt == flat.updatedAt)
        #expect(doc.contentLineCount == 5)
        #expect(doc.sources.count == 3)
        #expect(doc.backlinks.map(\.title) == ["Running"])
        #expect(doc.backlinks.map(\.noteID) == ["running"])
        #expect(doc.canForget)
        #expect(doc.coreCharacterLimit == nil)

        // Heading line
        #expect(doc.lines[0].isHeading)
        #expect(doc.lines[0].headingLevel == 1)
        #expect(doc.lines[0].editableText == "# Berlin flat")

        // Line 1: citation [1]
        #expect(doc.lines[1].isBullet)
        #expect(doc.lines[1].editableText == "- Moved in November.")
        #expect(doc.lines[1].citations.count == 1)
        #expect(doc.lines[1].citations[0].number == 1)
        #expect(!doc.lines[1].citations[0].isHandEdit)

        // Line 2: citations [2] and reused [1]
        #expect(doc.lines[2].citations.map(\.number) == [2, 1])

        // Line 3: hand edit shown as ✎ (number == nil, isHandEdit == true)
        #expect(doc.lines[3].isHandEdited)
        #expect(doc.lines[3].citations.count == 1)
        #expect(doc.lines[3].citations[0].isHandEdit)
        #expect(doc.lines[3].citations[0].number == nil)

        // Line 4: [[Note]] wiki links (one resolved, one unresolved)
        #expect(
            doc.lines[4].segments == [
                .text("- Near "),
                .wikiLink(target: "Running", resolvedID: "running"),
                .text(" trails and "),
                .wikiLink(target: "Unknown Place", resolvedID: nil),
                .text("."),
            ]
        )

        // Sources pane entries: numbered 1, 2, and "Your edit" (hand edit)
        #expect(doc.sources[0].number == 1)
        #expect(doc.sources[0].authorLabel == "You")
        #expect(doc.sources[1].number == 2)
        #expect(doc.sources[1].authorLabel == "Zwei")
        #expect(doc.sources[2].number == nil)
        #expect(doc.sources[2].isHandEdit)
        #expect(doc.sources[2].authorLabel == "Your edit")
    }

    @Test func coreNoteHasSizeMeterAndCannotBeForgotten() throws {
        let core = TopicNote(
            id: TopicNote.coreID,
            title: TopicNote.coreTitle,
            body: "- Lives in Berlin.\n- Prefers British English.",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            isCore: true
        )
        let store = InMemoryNoteStore(notes: [core])
        let links = try LinksView.rebuild(from: store)
        let doc = NoteDocument.parse(note: core, links: links) { _ in nil }

        #expect(!doc.canForget)
        #expect(doc.coreCharacterCount == core.body.count)
        #expect(doc.coreCharacterLimit == TopicNote.coreCharacterLimit)
        #expect(doc.contentLineCount == 2)
    }

    @Test func handEditAppendsYourEditSourceEntryAndReplacesLineCitations() async throws {
        let source = try SourceStore.open(at: nil, device: mac)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        let original1 = try source.append(.message("Boiler rattled on 15 Nov"))
        let original2 = try source.append(.message("Landlord is Herr Schmidt"))

        let flat = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: """
                - Boiler rattled on 15 Nov [\(original1.id)].
                - Landlord is Herr Schmidt [\(original2.id)].
                """,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try await notes.save(flat)

        let result = try await NoteHandEditor.editLine(
            in: flat,
            lineIndex: 0,
            newText: "- Boiler was replaced on 20 Nov.",
            source: source,
            notes: notes
        )

        // New Source entry appended with kind .handEdit.
        #expect(result.sourceEntry.kind == .handEdit)
        #expect(result.sourceEntry.text == "- Boiler was replaced on 20 Nov.")
        #expect(try source.entry(result.sourceEntry.id) == result.sourceEntry)

        // Edited line's citations are replaced by the new hand-edit entry; line 1 is untouched.
        let saved = try #require(try notes.note(named: "Berlin flat"))
        let lines = saved.body.components(separatedBy: .newlines)
        #expect(lines.count == 2)
        #expect(lines[0].contains(result.sourceEntry.id.description))
        #expect(!lines[0].contains(original1.id.description))
        #expect(lines[1].contains(original2.id.description))

        // Forgetting the original message no longer removes the edited line (§2.9).
        let afterForgettingOriginal = TopicNote.droppingLinesCiting([original1.id], in: saved.body)
        #expect(afterForgettingOriginal.contains("Boiler was replaced on 20 Nov."))

        // Forgetting the hand edit removes the edited line (§2.9).
        let afterForgettingEdit = TopicNote.droppingLinesCiting([result.sourceEntry.id], in: saved.body)
        #expect(!afterForgettingEdit.contains("Boiler was replaced on 20 Nov."))
        #expect(afterForgettingEdit.contains("Landlord is Herr Schmidt"))

        // Parsed document displays ✎ ("Your edit") on line 0 and [1] on line 1.
        let links = try LinksView.rebuild(from: notes)
        let doc = NoteDocument.parse(note: saved, links: links) { id in try? source.entry(id) }
        #expect(doc.lines[0].isHandEdited)
        #expect(doc.lines[0].citations[0].number == nil)
        #expect(doc.lines[1].citations[0].number == 1)
    }

    @Test func handEditOnCoreEnforces2000CharacterLimitBeforeWritingToSource() async throws {
        let source = try SourceStore.open(at: nil, device: mac)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        let core = TopicNote(
            id: TopicNote.coreID,
            title: TopicNote.coreTitle,
            body: "- Short fact.",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            isCore: true
        )
        try await notes.save(core)

        let tooLong = String(repeating: "x", count: TopicNote.coreCharacterLimit)
        await #expect(throws: MemoryStoreError.self) {
            try await NoteHandEditor.editLine(
                in: core,
                lineIndex: 0,
                newText: tooLong,
                source: source,
                notes: notes
            )
        }

        // Source must not have an orphaned hand-edit entry when validation failed.
        #expect(try source.newest(10).isEmpty)
    }

    @Test func handEditWinsOverConcurrentWriterToolsAndForcesReRead() async throws {
        let source = try SourceStore.open(at: nil, device: mac)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        let e1 = try source.append(.message("Lives in Munich"))
        let e2 = try source.append(.message("Enjoys cycling"))
        let initial = TopicNote(
            id: "profile",
            title: "Profile",
            body: "- Lives in Munich [\(e1.id)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try await notes.save(initial)

        // Writer starts and reads "Profile".
        let tools = WriterTools.make(notes: notes)
        let readTool = try #require(tools.first { $0.name == "read_topic_note" })
        let writeTool = try #require(tools.first { $0.name == "write_topic_note" })

        let firstRead = try await readTool.execute(["name": "Profile"], ToolContext(turn: EntryID())).text
        #expect(firstRead.contains("Lives in Munich"))

        // Concurrently (even on the SAME device!), the user hand-edits line 0 to "Lives in Berlin".
        let editResult = try await NoteHandEditor.editLine(
            in: initial,
            lineIndex: 0,
            newText: "- Lives in Berlin.",
            source: source,
            notes: notes
        )

        // Writer tries to save its stale revision: MUST be rejected so the hand edit wins!
        let staleWrite = try await writeTool.execute(
            [
                "title": "Profile",
                "body": "- Lives in Munich [\(e1.id)].\n- Enjoys cycling [\(e2.id)].",
            ],
            ToolContext(turn: EntryID())
        ).text
        #expect(staleWrite.lowercased().contains("conflict"))
        #expect(try notes.note(named: "Profile")?.body.contains("Lives in Berlin") == true)
        #expect(try notes.note(named: "Profile")?.body.contains("Lives in Munich") == false)

        // Writer re-reads the updated note, sees the hand edit, and revises on top of it.
        let secondRead = try await readTool.execute(["name": "Profile"], ToolContext(turn: EntryID())).text
        #expect(secondRead.contains("Lives in Berlin"))
        #expect(secondRead.contains(editResult.sourceEntry.id.description))

        let revisedWrite = try await writeTool.execute(
            [
                "title": "Profile",
                "body": "- Lives in Berlin. [\(editResult.sourceEntry.id)]\n- Enjoys cycling [\(e2.id)].",
            ],
            ToolContext(turn: EntryID())
        ).text
        #expect(revisedWrite.contains("Saved Topic note"))

        let finalNote = try #require(try notes.note(named: "Profile"))
        #expect(finalNote.body.contains("Lives in Berlin"))
        #expect(finalNote.body.contains("Enjoys cycling"))
        #expect(!finalNote.body.contains("Lives in Munich"))
    }
}

private extension NewEntry {
    static func reply(to target: EntryID, text: String) -> NewEntry {
        NewEntry(kind: .reply, target: target, text: text, status: .complete)
    }
}
