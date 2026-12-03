import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// Reminder Items in memory (design note 0004 §9): each change Zwei sees is a new version, Topic notes cite them,
/// dated ones reach the Timeline, and Forget redacts them without touching Apple Reminders.
@Suite struct ReminderItemsTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")

    private static let callAnna = Reminder(
        externalIdentifier: "ext-anna",
        localIdentifier: "local-anna",
        title: "Call Anna back",
        dueDate: date("2026-12-05T16:00:00Z"),
        listID: personal.id,
        listTitle: personal.title,
        lastModifiedDate: date("2026-12-01T10:00:00Z")
    )
    private static let passport = Reminder(
        externalIdentifier: "ext-passport",
        localIdentifier: "local-passport",
        title: "Renew the passport",
        notes: "Photos are in the top drawer.",
        dueDate: date("2026-12-04T09:00:00Z"),
        alarms: [.at(date("2026-12-04T09:00:00Z"))],
        listID: personal.id,
        listTitle: personal.title,
        lastModifiedDate: date("2026-12-01T10:00:00Z")
    )

    private struct Memory {
        let notes: MemoryNoteStore
        let writerGemini: ScriptedProvider
        let writer: MemoryWriter

        init(source: SourceStore) {
            let cloud = InMemoryMemoryCloudDatabase()
            let gemini = ScriptedProvider.gemini()
            let notes = MemoryNoteStore(cloud: cloud, source: source)
            self.notes = notes
            self.writerGemini = gemini
            self.writer = MemoryWriter(
                MemoryWriter.Configuration(source: source, notes: notes, cloud: cloud, providers: .scripted([gemini])))
        }
    }

    @Test func aCompletedReminderIsANewVersionTheWriterCitesWithItsCompletionDate() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal], reminders: [Self.callAnna])
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("reminders_get", ["reminder_id": "ext-anna"]),
            .text("Due Saturday at 16:00."),
            .toolCall("reminders_get", ["reminder_id": "ext-anna"]),
            .text("Done.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: RemindersTools.tools(client: fake, timeZone: Self.utc))

        _ = try await harness.engine.send("When do I need to call Anna?")
        _ = try await harness.settledReply(number: 1)

        var done = Self.callAnna
        done.isCompleted = true
        done.completionDate = Self.date("2026-12-02T16:05:00Z")
        done.lastModifiedDate = Self.date("2026-12-02T16:05:00Z")
        fake.upsert(done)

        _ = try await harness.engine.send("Did I call Anna?")
        _ = try await harness.settledReply(number: 2)

        // Both versions are kept, each its own Item entry, beside each other.
        let items = try harness.source.newest(30).filter { $0.kind == .item }
        #expect(items.map { $0.item?.serviceID } == ["ext-anna", "ext-anna"])
        #expect(items[0].item?.versionID != items[1].item?.versionID)
        let versions = try harness.source.itemContents(service: .reminders, serviceID: "ext-anna")
        #expect(versions.count == 2)
        #expect(versions.contains { $0.text.contains("Status: Not completed") })
        #expect(versions.contains { $0.text.contains("Status: Completed 2026-12-02T16:05:00Z") })

        // The Writer reads the newer version with its status and cites it in a Topic note.
        let completed = items[1]
        let memory = Memory(source: harness.source)
        memory.writerGemini.script(
            .toolCall(
                "write_topic_note",
                ["title": "Done this week", "body": "- Called Anna back on 2026-12-02T16:05:00Z [\(completed.id)]."]),
            .text("Done."))

        let outcome = await memory.writer.runNow(reason: .manual)

        guard case .completed = outcome else {
            Issue.record("Expected a completed Writer run, got \(outcome)")
            return
        }
        let writerPrompt = try #require(memory.writerGemini.receivedPrompts.first)
        #expect(writerPrompt.contains("[\(completed.id)]"))
        #expect(writerPrompt.contains("Status: Completed 2026-12-02T16:05:00Z"))
        let note = try #require(try memory.notes.note(named: "Done this week"))
        #expect(note.body.contains("[\(completed.id)]"))

        // The completion lands on the Timeline on its day, citing the Reminder Item.
        let timeline = try TimelineView.rebuild(from: memory.notes)
        #expect(timeline.events.map(\.date) == [Self.date("2026-12-02T00:00:00Z")])
        #expect(timeline.events.map(\.citedEntries) == [[completed.id]])
    }

    @Test func forgettingAReminderItemRedactsEveryVersionAndNeverCallsReminders() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal], reminders: [Self.passport])
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("reminders_get", ["reminder_id": "ext-passport"]),
            .text("Friday at 09:00."),
            .toolCall("reminders_get", ["reminder_id": "ext-passport"]),
            .text("Moved to Monday."),
            .toolCall("reminders_get", ["reminder_id": "ext-passport"]),
            .text("It's still there, due Monday.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: RemindersTools.tools(client: fake, timeZone: Self.utc))

        _ = try await harness.engine.send("When is the passport reminder?")
        _ = try await harness.settledReply(number: 1)
        var moved = Self.passport
        moved.dueDate = Self.date("2026-12-07T09:00:00Z")
        moved.alarms = [.at(Self.date("2026-12-07T09:00:00Z"))]
        moved.lastModifiedDate = Self.date("2026-12-03T12:00:00Z")
        fake.upsert(moved)
        _ = try await harness.engine.send("And now?")
        _ = try await harness.settledReply(number: 2)

        let items = try harness.source.newest(30).filter { $0.kind == .item }
        #expect(items.count == 2)
        let latest = items[1]

        // The Writer notes the dated Reminder, copying its due time as the Item gives it; it reaches the Timeline.
        let memory = Memory(source: harness.source)
        memory.writerGemini.script(
            .toolCall(
                "write_topic_note",
                ["title": "Errands", "body": "- Renew the passport, due 2026-12-07T09:00:00Z [\(latest.id)]."]),
            .text("Done."))
        _ = await memory.writer.runNow(reason: .manual)
        let before = try TimelineView.rebuild(from: memory.notes)
        #expect(before.events.map(\.date) == [Self.date("2026-12-07T00:00:00Z")])
        #expect(before.events.map(\.noteTitle) == ["Errands"])

        // Forget the Reminder Item from the Chat: every version goes, and so does the note resting on it.
        let callsBeforeForget = fake.calls
        let preview = try Forget.preview(.entry(latest.id), source: harness.source, notes: memory.notes)
        #expect(preview.items == [ItemReference(service: .reminders, serviceID: "ext-passport")])
        #expect(Set(preview.redactions.filter { $0.kind == .item }.map(\.id)) == Set(items.map(\.id)))
        #expect(preview.notes.map(\.title) == ["Errands"])
        #expect(preview.notes.first?.disappears == true)

        try await Forget.confirm(preview, source: harness.source, notes: memory.notes)

        // Apple Reminders is never touched: no call of any kind, and the Reminder is still there.
        #expect(fake.calls == callsBeforeForget)
        #expect(fake.allReminders.map(\.id) == ["ext-passport"])
        for item in items {
            let redacted = try #require(try harness.source.entry(item.id))
            #expect(redacted.isForgotten)
            #expect(redacted.item == nil)
        }
        #expect(try harness.source.itemContents(service: .reminders, serviceID: "ext-passport").isEmpty)
        let hits = try harness.source.search("\"top drawer\"", limit: 5).map(\.kind.rawValue)
        #expect(hits.isEmpty)
        let survivingReplies = try harness.source.newest(30).filter { $0.kind == .reply && !$0.isForgotten }
        #expect(!survivingReplies.flatMap(\.toolResults).contains { $0.text.contains("top drawer") })
        #expect(try memory.notes.note(named: "Errands") == nil)
        #expect(try TimelineView.rebuild(from: memory.notes).events.isEmpty)

        // Zwei sees the Reminder again only when a later read brings it back.
        _ = try await harness.engine.send("Is the passport reminder still there?")
        _ = try await harness.settledReply(number: 3)

        #expect(fake.calls.count == callsBeforeForget.count + 1)
        #expect(fake.calls.last == .reminder(identifier: "ext-passport"))
        let readAgain = try #require(gemini.requests.last).toolResults.joined(separator: "\n")
        #expect(readAgain.contains("Renew the passport"))
    }
}
