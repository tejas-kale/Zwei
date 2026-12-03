import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Creating Reminders by message through whole Turns: permission by message versus a Proposal, the default nudge
/// time, the Zwei list, result entries and Undo, all against the fake Reminders client.
@Suite struct RemindersWriteTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    /// Thursday 3 December 2026, midday.
    private static let now = date("2026-12-03T12:00:00Z")

    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")
    private static let shopping = RemindersList(id: "list-shopping", title: "Shopping", accountTitle: "iCloud")

    private static func create(
        _ title: String, date: String, time: String = "", dateWords: String, timeWords: String = "",
        list: String = ""
    ) -> ScriptedReply {
        .toolCall(
            "reminders_create",
            [
                "title": title, "due_date": date, "due_time": time, "date_words": dateWords,
                "time_words": timeWords, "list": list, "notes": "", "source_item": "",
                "repeat_rule": "", "repeat_words": "", "suggested": "",
            ])
    }

    private struct Turn {
        let runner: TurnRunner
        let source: SourceStore

        var entries: [SourceEntry] { (try? source.newest(100)) ?? [] }
        var proposals: [SourceEntry] { entries.filter { $0.kind == .proposal } }
        var writeResults: [SourceEntry] { entries.filter { $0.kind == .writeResult } }
    }

    /// Sends `message` on a runner whose Brain makes `replies`, and waits for the Turn to finish.
    private static func turn(
        _ message: String,
        replies: [ScriptedReply],
        fake: FakeRemindersClient,
        settings: RemindersWriteSettings = RemindersWriteSettings(timeZone: RemindersWriteTests.utc)
    ) async throws -> Turn {
        let gemini = ScriptedProvider.gemini()
        for reply in replies { gemini.script(reply) }
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let registry = WriteToolRegistry(reminders: fake, remindersSettings: { settings })
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), writeRegistry: registry, clock: { RemindersWriteTests.now }))
        _ = try await runner.send(message)
        _ = try await eventually(.seconds(10)) { try source.newest(50).last { $0.kind == .reply } }
        _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        return Turn(runner: runner, source: source)
    }

    @Test func aDateAndTimeInTheMessageSetsTheReminderAtOnceInTheZweiListWithAnAlarm() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to call Anna on Friday at 9",
            replies: [
                Self.create("call Anna", date: "2026-12-04", time: "09:00", dateWords: "on Friday", timeWords: "at 9"),
                .text("Set."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let due = Self.date("2026-12-04T09:00:00Z")
        let reminder = try #require(fake.allReminders.first)
        #expect(fake.allReminders.count == 1)
        #expect(reminder.title == "call Anna")
        #expect(reminder.dueDate == due)
        #expect(reminder.alarms == [.at(due)])
        // Connect had not made the Zwei list here, so the first create made it.
        #expect(reminder.listTitle == "Zwei")
        #expect(fake.allLists.map(\.title) == ["Reminders", "Zwei"])

        let result = try #require(turn.writeResults.last)
        #expect(result.text == "Reminder set: call Anna, Fri 09:00")
        #expect(result.writeResult?.results.first?.undo != nil)
    }

    @Test func aDateWithoutATimeUsesTheDefaultNudgeTimeAndRunsAtOnce() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to renew the passport on Friday",
            replies: [
                Self.create("renew the passport", date: "2026-12-04", dateWords: "on Friday"),
                .text("Set for Friday."),
            ],
            fake: fake,
            settings: RemindersWriteSettings(nudgeHour: 8, nudgeMinute: 30, timeZone: Self.utc))
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let due = Self.date("2026-12-04T08:30:00Z")
        let reminder = try #require(fake.allReminders.first)
        #expect(reminder.dueDate == due)
        #expect(reminder.alarms == [.at(due)])
        #expect(turn.writeResults.last?.text == "Reminder set: renew the passport, Fri 08:30")
    }

    @Test func noDateEndsTheTurnWithAProposalOfZweisSuggestedDateAndConfirmSetsIt() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to renew the passport",
            replies: [
                Self.create("renew the passport", date: "2026-12-05", dateWords: ""),
                .text("I suggest Saturday; confirm to set it."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.createdDrafts.isEmpty)
        #expect(turn.writeResults.isEmpty)
        let proposal = try #require(turn.proposals.last)
        let write = try #require(proposal.proposal?.writes.first)
        #expect(proposal.proposal?.writes.count == 1)
        #expect(write.service == .reminders)
        #expect(write.kind == .remindersCreate)
        #expect(write.details.contains(ItemDetail(label: "Due", value: "Sat 09:00")))
        #expect(write.details.contains(ItemDetail(label: "Date", value: "Suggested by Zwei")))

        guard case .completed(let result) = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let reminder = try #require(fake.allReminders.first)
        #expect(reminder.dueDate == Self.date("2026-12-05T09:00:00Z"))
        #expect(reminder.listTitle == "Zwei")
        #expect(result.text == "Reminder set: renew the passport, Sat 09:00")
    }

    @Test func aTimeTheMessageDidNotGiveNeedsAProposal() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to call Anna on Friday",
            replies: [
                Self.create("call Anna", date: "2026-12-04", time: "15:00", dateWords: "on Friday"),
                .text("Proposed for 3pm."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.createdDrafts.isEmpty)
        #expect(turn.proposals.count == 1)
    }

    @Test func aListTheMessageNamesTakesTheReminderInsteadOfTheZweiList() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal, Self.shopping])
        let turn = try await Self.turn(
            "Remind me to buy oat milk on Saturday at 10am, put it in my Shopping list",
            replies: [
                Self.create(
                    "buy oat milk", date: "2026-12-05", time: "10:00", dateWords: "on Saturday", timeWords: "10am",
                    list: "Shopping"),
                .text("Added to Shopping."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let reminder = try #require(fake.allReminders.first)
        #expect(reminder.listTitle == "Shopping")
        #expect(fake.allLists.map(\.title) == ["Reminders", "Shopping"])
        #expect(turn.writeResults.last?.text == "Reminder set: buy oat milk, Sat 10:00, in Shopping")
    }

    @Test func theZweiListChosenInSettingsTakesUnnamedCreates() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal, Self.shopping])
        let turn = try await Self.turn(
            "Remind me to call Anna on Friday at 9",
            replies: [
                Self.create("call Anna", date: "2026-12-04", time: "09:00", dateWords: "on Friday", timeWords: "at 9"),
                .text("Set."),
            ],
            fake: fake,
            settings: RemindersWriteSettings(zweiListID: Self.personal.id, zweiListTitle: "Reminders", timeZone: Self.utc))
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.allReminders.first?.listTitle == "Reminders")
        #expect(fake.allLists.count == 2)
    }

    @Test func undoAfterACreateRemovesTheReminder() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to call Anna on Friday at 9",
            replies: [
                Self.create("call Anna", date: "2026-12-04", time: "09:00", dateWords: "on Friday", timeWords: "at 9"),
                .text("Set."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        let created = try #require(fake.allReminders.first)
        let result = try #require(turn.writeResults.last)
        let write = try #require(result.writeResult?.results.first)
        try await turn.runner.undoWrite(writeID: write.id, in: result.id)

        #expect(fake.allReminders.isEmpty)
        #expect(fake.deletedIdentifiers == [created.id])
        #expect(turn.entries.contains { $0.kind == .writeUndo && $0.target == result.id })
    }

    @Test func severalRemindersInOneMessageAreSetTogether() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to call Anna on Monday at 9am and to pay the cleaner on Tuesday at 10am",
            replies: [
                Self.create("call Anna", date: "2026-12-07", time: "09:00", dateWords: "on Monday", timeWords: "9am"),
                Self.create(
                    "pay the cleaner", date: "2026-12-08", time: "10:00", dateWords: "on Tuesday", timeWords: "10am"),
                .text("Both set."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(fake.allReminders.map(\.title) == ["call Anna", "pay the cleaner"])
        #expect(fake.allReminders.map(\.dueDate) == [Self.date("2026-12-07T09:00:00Z"), Self.date("2026-12-08T10:00:00Z")])
        let result = try #require(turn.writeResults.last)
        #expect(result.writeResult?.results.map(\.summary) == [
            "Reminder set: call Anna, Mon 09:00", "Reminder set: pay the cleaner, Tue 10:00",
        ])
        #expect(result.writeResult?.results.allSatisfy { $0.undo != nil } == true)
    }
}
