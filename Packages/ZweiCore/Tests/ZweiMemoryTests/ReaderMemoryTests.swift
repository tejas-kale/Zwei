import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

@Suite struct ReaderMemoryTests {
    let device = DeviceID("test-mac")

    func makeStore(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws -> SourceStore {
        let tick = Mutex(start)
        return try SourceStore.open(at: nil, device: device) {
            tick.withLock { current in
                current = current.addingTimeInterval(60)
                return current
            }
        }
    }

    @Test func recentIsRebuiltByCodeFromSourceAndNotes() throws {
        let source = try makeStore()
        let first = try source.append(.message("Signed the Berlin flat lease"))
        let second = try source.append(.message("Boiler started rattling"))
        let third = try source.append(NewEntry(kind: .reply, target: second.id, text: "I can note that for you.", status: .complete))

        let core = TopicNote(
            id: "core", title: "Core", body: "Lives in Berlin.", updatedAt: Date(timeIntervalSince1970: 1_800_000_500),
            isCore: true)
        let olderNote = TopicNote(
            id: "running", title: "Running", body: "# Running\n\nHalf-marathon on 15 March.",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100))
        let newerNote = TopicNote(
            id: "berlin-flat", title: "Berlin flat", body: "# Berlin flat\n\nBoiler rattled in November [\(second.id)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_900))
        let notes = InMemoryNoteStore(notes: [core, olderNote, newerNote])

        let recent = try RecentView.rebuild(from: source, notes: notes, entryLimit: 2, noteLimit: 5)

        // Newest Source entries, newest first, bounded by entryLimit.
        #expect(recent.entries.map(\.id) == [third.id, second.id])
        #expect(!recent.entries.map(\.id).contains(first.id))
        // Most recently changed Topic notes first, excluding Core.
        #expect(recent.notes.map(\.id) == ["berlin-flat", "running"])
        #expect(recent.notes[0].summary.contains("Boiler rattled"))

        let context = try ReaderContext.build(from: source, notes: notes, recentEntryLimit: 2)
        let rendered = context.rendered()
        #expect(rendered.contains("Lives in Berlin."))
        #expect(rendered.contains("Berlin flat"))
        #expect(rendered.contains("Boiler started rattling"))
    }

    @Test func recentRebuildsCleanlyWhenNoNotesExistYet() throws {
        let source = try makeStore()
        let entry = try source.append(.message("Hello Zwei"))

        let recent = try RecentView.rebuild(from: source, notes: EmptyNoteStore())
        #expect(recent.entries.map(\.id) == [entry.id])
        #expect(recent.notes.isEmpty)
    }

    @Test func readerToolsCoverSearchRegexReadNoteAndFollowLinks() async throws {
        let source = try makeStore()
        let boiler = try source.append(.message("The boiler in the basement needs bleeding before winter."))
        let strongBoiler = try source.append(.message("Boiler check: boiler valve leaked near the boiler pipe."))
        let context = ToolContext(turn: EntryID())

        // With EmptyNoteStore (before the Writer exists): read-note and follow-Links work and return empty cleanly.
        let emptyTools = ReaderTools.make(source: source, notes: EmptyNoteStore())
        #expect(emptyTools.map(\.name) == ["search_source", "regex_source", "read_topic_note", "follow_links"])

        let search = try #require(emptyTools.first { $0.name == "search_source" })
        let searchOutput = try await search.execute(["query": "boiler"], context).text
        #expect(searchOutput.contains(strongBoiler.id.description))
        #expect(searchOutput.contains(boiler.id.description))
        // BM25 order preserved in tool output: strongBoiler appears before boiler.
        let strongPos = try #require(searchOutput.range(of: strongBoiler.id.description)?.lowerBound)
        let weakPos = try #require(searchOutput.range(of: boiler.id.description)?.lowerBound)
        #expect(strongPos < weakPos)

        let regex = try #require(emptyTools.first { $0.name == "regex_source" })
        let regexOutput = try await regex.execute(["pattern": #"boiler\s+valve"#, ], context).text
        #expect(regexOutput.contains(strongBoiler.id.description))
        #expect(!regexOutput.contains(boiler.id.description))
        let invalidRegexOut = try await regex.execute(["pattern": "[unclosed"], context).text
        #expect(invalidRegexOut.localizedCaseInsensitiveContains("invalid regular expression"))

        let readEmpty = try #require(emptyTools.first { $0.name == "read_topic_note" })
        let readEmptyOut = try await readEmpty.execute(["name": "Berlin flat"], context).text
        #expect(readEmptyOut.localizedCaseInsensitiveContains("no topic note"))

        let linksEmpty = try #require(emptyTools.first { $0.name == "follow_links" })
        let linksEmptyOut = try await linksEmpty.execute(["target": "Berlin flat"], context).text
        #expect(linksEmptyOut.localizedCaseInsensitiveContains("no links"))

        // With populated notes: read-note and follow-Links return note content, wiki links, backlinks and citations.
        let flat = TopicNote(
            id: "berlin-flat", title: "Berlin flat",
            body: "Boiler needs bleeding [\(boiler.id)]. See [[Heating]] for plumber details.",
            updatedAt: Date(timeIntervalSince1970: 1_800_001_000))
        let heating = TopicNote(
            id: "heating", title: "Heating",
            body: "Plumber visited [[Berlin flat]] after valve leak [\(strongBoiler.id)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_002_000))
        let populatedTools = ReaderTools.make(source: source, notes: InMemoryNoteStore(notes: [flat, heating]))

        let readNote = try #require(populatedTools.first { $0.name == "read_topic_note" })
        let noteOut = try await readNote.execute(["name": "Berlin flat"], context).text
        #expect(noteOut.contains("Berlin flat"))
        #expect(noteOut.contains("Boiler needs bleeding"))

        let followLinks = try #require(populatedTools.first { $0.name == "follow_links" })
        let byNote = try await followLinks.execute(["target": "Berlin flat"], context).text
        #expect(byNote.contains("Heating"))
        #expect(byNote.contains(boiler.id.description))
        #expect(byNote.contains("basement needs bleeding"))

        let byEntry = try await followLinks.execute(["target": strongBoiler.id.description], context).text
        #expect(byEntry.contains("Heating"))
    }
}
