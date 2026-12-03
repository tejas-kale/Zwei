import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Recurring Reminders through whole Turns: a plainly stated rule runs at once, a vague one becomes a Proposal with
/// Zwei's suggested rule, reading shows the rule, and undoing a delete brings the rule back. Also how a message must
/// name Apple's default list, whose title "Reminders" is an everyday word. All against the fake Reminders client.
@Suite struct RemindersRecurrenceTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    /// Thursday 3 December 2026, midday.
    private static let now = date("2026-12-03T12:00:00Z")

    private static let zwei = RemindersList(id: "list-zwei", title: "Zwei", accountTitle: "iCloud")
    /// Apple's default list.
    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")
    private static let settings = RemindersWriteSettings(zweiListID: zwei.id, zweiListTitle: zwei.title, timeZone: utc)

    private static let firstMonday = ReminderRecurrence(
        frequency: .monthly, daysOfTheWeek: [.init(weekday: 2, weekNumber: 1)])
    private static let saturdays = ReminderRecurrence(frequency: .weekly, daysOfTheWeek: [.init(weekday: 7)])

    private static let plants = Reminder(
        externalIdentifier: "ext-plants", title: "Water the plants", notes: "The ferns too",
        dueDate: date("2026-12-05T08:00:00Z"), alarms: [.at(date("2026-12-05T08:00:00Z"))], recurrence: saturdays,
        listID: zwei.id, listTitle: zwei.title, lastModifiedDate: date("2026-12-01T10:00:00Z"))
    private static let dentist = Reminder(
        externalIdentifier: "ext-dentist", title: "Book the dentist", dueDate: date("2026-12-08T10:00:00Z"),
        alarms: [.at(date("2026-12-08T10:00:00Z"))], listID: personal.id, listTitle: personal.title,
        lastModifiedDate: date("2026-12-01T10:00:00Z"))

    private static func fake(_ reminders: [Reminder] = []) -> FakeRemindersClient {
        FakeRemindersClient(lists: [zwei, personal], reminders: reminders)
    }

    private static func create(
        _ title: String, date: String, time: String = "", dateWords: String = "", timeWords: String = "",
        rule: String, repeatWords: String
    ) -> ScriptedReply {
        .toolCall(
            "reminders_create",
            [
                "title": title, "due_date": date, "due_time": time, "date_words": dateWords,
                "time_words": timeWords, "list": "", "notes": "", "source_item": "", "repeat_rule": rule, "suggested": "",
                "repeat_words": repeatWords,
            ])
    }

    private static func list() -> ScriptedReply {
        .toolCall("reminders_list", ["list": "", "status": "", "due_start": "", "due_end": ""])
    }

    private static func delete(_ reminder: Reminder) -> ScriptedReply {
        .toolCall("reminders_delete", ["reminder_id": reminder.id, "title": reminder.title])
    }

    private struct Turn {
        let runner: TurnRunner
        let source: SourceStore

        var entries: [SourceEntry] { (try? source.newest(100)) ?? [] }
        var proposals: [SourceEntry] { entries.filter { $0.kind == .proposal } }
        var writeResults: [SourceEntry] { entries.filter { $0.kind == .writeResult } }

        func undoLast() async throws {
            let result = try #require(writeResults.last)
            let write = try #require(result.writeResult?.results.first)
            try await runner.undoWrite(writeID: write.id, in: result.id)
        }
    }

    /// Sends `message` on a runner whose Brain makes `replies` (with the Reminders read tools and Writes), and waits
    /// for the Turn to finish.
    private static func turn(_ message: String, replies: [ScriptedReply], fake: FakeRemindersClient) async throws -> Turn {
        let gemini = ScriptedProvider.gemini()
        for reply in replies { gemini.script(reply) }
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let registry = WriteToolRegistry(reminders: fake, remindersSettings: { RemindersRecurrenceTests.settings })
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]),
                tools: RemindersTools.tools(client: fake, timeZone: utc), writeRegistry: registry,
                clock: { RemindersRecurrenceTests.now }, timeZone: utc))
        _ = try await runner.send(message)
        _ = try await eventually(.seconds(10)) { try source.newest(50).last { $0.kind == .reply } }
        _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        return Turn(runner: runner, source: source)
    }

    @Test func aPlainlyStatedRuleSetsARecurringReminderAtOnceAndReadingItShowsTheRule() async throws {
        let fake = Self.fake()
        let turn = try await Self.turn(
            "Remind me every first Monday at 10 to pay the cleaner",
            replies: [
                Self.create(
                    "pay the cleaner", date: "2026-12-07", time: "10:00", timeWords: "at 10",
                    rule: "FREQ=MONTHLY;BYDAY=1MO", repeatWords: "every first Monday"),
                Self.list(),
                .text("Set for the first Monday of every month."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let due = Self.date("2026-12-07T10:00:00Z")
        let reminder = try #require(fake.allReminders.first { $0.title == "pay the cleaner" })
        #expect(reminder.recurrence == Self.firstMonday)
        #expect(reminder.dueDate == due)
        #expect(reminder.alarms == [.at(due)])
        #expect(reminder.listID == Self.zwei.id)
        #expect(turn.writeResults.last?.text == "Reminder set: pay the cleaner, Mon 10:00, every month on the first Mon")

        // Read back in the same Turn, its Item carries the rule.
        let item = try #require(turn.entries.compactMap(\.item).first { $0.serviceID == reminder.id })
        #expect(item.details.contains(ItemDetail(label: "Repeats", value: "Every month on the first Mon")))
    }

    @Test func aVagueRuleBecomesAProposalWithZweisSuggestedRuleAndConfirmSetsIt() async throws {
        let fake = Self.fake()
        let turn = try await Self.turn(
            "Remind me regularly to water the plants",
            replies: [
                Self.create(
                    "water the plants", date: "2026-12-05", rule: "FREQ=WEEKLY;BYDAY=SA", repeatWords: "regularly"),
                .text("I suggest every Saturday; confirm to set it."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.createdDrafts.isEmpty)
        #expect(turn.writeResults.isEmpty)
        let proposal = try #require(turn.proposals.last)
        let write = try #require(proposal.proposal?.writes.first)
        #expect(write.kind == .remindersCreate)
        #expect(write.summary == "Set Reminder: water the plants, Sat 09:00, every week on Sat")
        #expect(write.details.contains(ItemDetail(label: "Repeats", value: "Every week on Sat")))
        #expect(write.details.contains(ItemDetail(label: "Repeat", value: "Suggested by Zwei")))

        guard case .completed(let result) = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let reminder = try #require(fake.allReminders.first)
        #expect(reminder.recurrence == Self.saturdays)
        #expect(reminder.dueDate == Self.date("2026-12-05T09:00:00Z"))
        #expect(result.text == "Reminder set: water the plants, Sat 09:00, every week on Sat")
    }

    @Test func undoingTheDeleteOfARecurringReminderBringsItBackWithItsRule() async throws {
        let fake = Self.fake([Self.plants])
        let turn = try await Self.turn(
            "Delete the plants reminder",
            replies: [Self.list(), Self.delete(Self.plants), .text("Deleted.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(fake.allReminders.isEmpty)

        try await turn.undoLast()
        let back = try #require(fake.allReminders.first)
        #expect(back.id != Self.plants.id)
        #expect(back.title == "Water the plants")
        #expect(back.recurrence == Self.saturdays)
        #expect(back.dueDate == Self.plants.dueDate)
        #expect(back.alarms == Self.plants.alarms)
        #expect(back.listID == Self.zwei.id)
    }

    @Test func theWordRemindersAloneDoesNotNameApplesDefaultList() async throws {
        let fake = Self.fake([Self.dentist])
        // "my reminders" is Reminders in general, not the list called "Reminders".
        let loose = try await Self.turn(
            "Delete the dentist reminder from my reminders",
            replies: [Self.list(), Self.delete(Self.dentist), .text("Proposed.")],
            fake: fake)
        defer { Task { try? await loose.runner.close() } }
        #expect(fake.changes.isEmpty)
        #expect(loose.proposals.last?.proposal?.writes.first?.summary == "Delete Reminder: Book the dentist")

        let named = try await Self.turn(
            "Delete the dentist reminder in my Reminders list",
            replies: [Self.list(), Self.delete(Self.dentist), .text("Deleted.")],
            fake: fake)
        defer { Task { try? await named.runner.close() } }
        #expect(named.proposals.isEmpty)
        #expect(fake.deletedIdentifiers == [Self.dentist.id])
    }
}
