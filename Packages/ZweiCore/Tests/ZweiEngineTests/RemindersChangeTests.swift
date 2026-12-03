import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Completing, un-completing, rescheduling, editing and deleting Reminders through whole Turns: permission by
/// message versus a Proposal (an ambiguous target, a Reminder outside the Zwei list), Confirm on a changed Reminder,
/// and Undo of each change, all against the fake Reminders client.
@Suite struct RemindersChangeTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    /// Thursday 3 December 2026, midday.
    private static let now = date("2026-12-03T12:00:00Z")

    private static let zwei = RemindersList(id: "list-zwei", title: "Zwei", accountTitle: "iCloud")
    private static let personal = RemindersList(id: "list-personal", title: "Personal", accountTitle: "iCloud")
    private static let settings = RemindersWriteSettings(zweiListID: zwei.id, zweiListTitle: zwei.title, timeZone: utc)

    private static let passport = Reminder(
        externalIdentifier: "ext-passport", localIdentifier: "local-passport", title: "Renew passport",
        dueDate: date("2026-12-04T09:00:00Z"), alarms: [.at(date("2026-12-04T09:00:00Z"))], listID: zwei.id,
        listTitle: zwei.title, lastModifiedDate: date("2026-12-01T10:00:00Z"))
    private static let callAnna = Reminder(
        externalIdentifier: "ext-call-anna", title: "Call Anna", notes: "About the flat",
        dueDate: date("2026-12-05T16:00:00Z"), alarms: [.at(date("2026-12-05T16:00:00Z"))], listID: zwei.id,
        listTitle: zwei.title, lastModifiedDate: date("2026-12-01T10:00:00Z"))
    private static let emailAnna = Reminder(
        externalIdentifier: "ext-email-anna", title: "Email Anna the draft", listID: zwei.id, listTitle: zwei.title,
        lastModifiedDate: date("2026-12-01T10:00:00Z"))
    private static let dentist = Reminder(
        externalIdentifier: "ext-dentist", title: "Book the dentist", dueDate: date("2026-12-08T10:00:00Z"),
        alarms: [.at(date("2026-12-08T10:00:00Z"))], listID: personal.id, listTitle: personal.title,
        lastModifiedDate: date("2026-12-01T10:00:00Z"))

    private static func fake(_ reminders: [Reminder]) -> FakeRemindersClient {
        FakeRemindersClient(lists: [zwei, personal], reminders: reminders)
    }

    private static func list(status: String = "") -> ScriptedReply {
        .toolCall("reminders_list", ["list": "", "status": status, "due_start": "", "due_end": ""])
    }

    private static func change(_ tool: String, _ reminder: Reminder, _ extra: [String: String] = [:]) -> ScriptedReply {
        .toolCall(tool, ["reminder_id": reminder.id, "title": reminder.title].merging(extra) { _, new in new })
    }

    private static func reschedule(
        _ reminder: Reminder, date: String, time: String = "", dateWords: String, timeWords: String = ""
    ) -> ScriptedReply {
        change(
            "reminders_reschedule", reminder,
            ["due_date": date, "due_time": time, "date_words": dateWords, "time_words": timeWords])
    }

    private struct Turn {
        let runner: TurnRunner
        let source: SourceStore

        var entries: [SourceEntry] { (try? source.newest(100)) ?? [] }
        var proposals: [SourceEntry] { entries.filter { $0.kind == .proposal } }
        var writeResults: [SourceEntry] { entries.filter { $0.kind == .writeResult } }

        /// Undoes the one Write of the newest result entry.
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
        let registry = WriteToolRegistry(reminders: fake, remindersSettings: { RemindersChangeTests.settings })
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]),
                tools: RemindersTools.tools(client: fake, timeZone: utc), writeRegistry: registry,
                clock: { RemindersChangeTests.now }, timeZone: utc))
        _ = try await runner.send(message)
        _ = try await eventually(.seconds(10)) { try source.newest(50).last { $0.kind == .reply } }
        _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        return Turn(runner: runner, source: source)
    }

    private static func current(_ reminder: Reminder, in fake: FakeRemindersClient) -> Reminder? {
        fake.allReminders.first { $0.id == reminder.id }
    }

    // MARK: At once on an unambiguous message, with Undo

    @Test func doneWithThePassportCompletesItAtOnceAndUndoUncompletesIt() async throws {
        let fake = Self.fake([Self.passport, Self.callAnna])
        let turn = try await Self.turn(
            "Done with the passport",
            replies: [Self.list(), Self.change("reminders_complete", Self.passport), .text("Ticked off.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(fake.changes == [.completeReminder(identifier: Self.passport.id)])
        #expect(Self.current(Self.passport, in: fake)?.isCompleted == true)
        let result = try #require(turn.writeResults.last)
        #expect(result.text == "Reminder done: Renew passport")
        #expect(result.writeResult?.results.first?.undo != nil)

        try await turn.undoLast()
        #expect(Self.current(Self.passport, in: fake)?.isCompleted == false)
        #expect(turn.entries.contains { $0.kind == .writeUndo && $0.target == result.id })
    }

    @Test(arguments: ["Reopen the passport reminder", "Not done after all with the passport reminder"])
    func reopeningACompletedReminderUncompletesItAtOnceAndUndoCompletesItAgain(message: String) async throws {
        var done = Self.passport
        done.isCompleted = true
        done.completionDate = Self.date("2026-12-02T18:00:00Z")
        let fake = Self.fake([done])
        let turn = try await Self.turn(
            message,
            replies: [Self.list(status: "completed"), Self.change("reminders_uncomplete", done), .text("Reopened.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(fake.changes == [.uncompleteReminder(identifier: done.id)])
        #expect(Self.current(done, in: fake)?.isCompleted == false)
        #expect(turn.writeResults.last?.text == "Reminder reopened: Renew passport")

        try await turn.undoLast()
        #expect(Self.current(done, in: fake)?.isCompleted == true)
    }

    @Test(arguments: [
        "Reopen the passport reminder if it's not done",
        "Don't mark as not done the passport reminder",
    ])
    func conditionalOrNegatedReopeningRequiresAProposal(message: String) async throws {
        var done = Self.passport
        done.isCompleted = true
        let fake = Self.fake([done])
        let turn = try await Self.turn(
            message,
            replies: [Self.list(status: "completed"), Self.change("reminders_uncomplete", done), .text("Proposed.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.changes.isEmpty)
        #expect(turn.proposals.last?.proposal?.writes.first?.kind == .remindersUncomplete)
    }

    @Test func movingThePassportReminderToMondayKeepsItsTimeAndAlarmAndUndoMovesItBack() async throws {
        let fake = Self.fake([Self.passport, Self.callAnna])
        let turn = try await Self.turn(
            "Move the passport reminder to Monday",
            replies: [
                Self.list(), Self.reschedule(Self.passport, date: "2026-12-07", dateWords: "to Monday"),
                .text("Moved to Monday."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let monday = Self.date("2026-12-07T09:00:00Z")
        let moved = try #require(Self.current(Self.passport, in: fake))
        #expect(moved.dueDate == monday)
        #expect(moved.alarms == [.at(monday)])
        #expect(turn.writeResults.last?.text == "Reminder moved: Renew passport, Mon 09:00")

        try await turn.undoLast()
        let back = try #require(Self.current(Self.passport, in: fake))
        #expect(back.dueDate == Self.passport.dueDate)
        #expect(back.alarms == Self.passport.alarms)
    }

    @Test func aTimeTheMessageGivesMovesTheAlarmToItAndARecurringReminderKeepsItsRule() async throws {
        var plants = Self.emailAnna
        plants.externalIdentifier = "ext-plants"
        plants.title = "Water the plants"
        plants.dueDate = Self.date("2026-12-05T08:00:00Z")
        plants.alarms = [.at(Self.date("2026-12-05T08:00:00Z"))]
        plants.recurrence = ReminderRecurrence(frequency: .weekly, daysOfTheWeek: [.init(weekday: 7)])
        let fake = Self.fake([plants])
        let turn = try await Self.turn(
            "Move the plants reminder to Sunday at 10am",
            replies: [
                Self.list(),
                Self.reschedule(plants, date: "2026-12-06", time: "10:00", dateWords: "to Sunday", timeWords: "10am"),
                .text("Moved."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let sunday = Self.date("2026-12-06T10:00:00Z")
        let moved = try #require(Self.current(plants, in: fake))
        #expect(moved.dueDate == sunday)
        #expect(moved.alarms == [.at(sunday)])
        #expect(moved.recurrence == plants.recurrence)
    }

    @Test(arguments: [false, true])
    func deletingTheCallAnnaReminderRunsAtOnceAndUndoRecreatesItWithTheSameContents(completed: Bool) async throws {
        var reminder = Self.callAnna
        reminder.isCompleted = completed
        reminder.completionDate = completed ? Self.date("2026-12-01T10:00:00Z") : nil
        let fake = Self.fake([reminder, Self.emailAnna])
        let turn = try await Self.turn(
            "Delete the call Anna reminder",
            replies: [Self.list(status: completed ? "completed" : "incomplete"), Self.change("reminders_delete", reminder), .text("Deleted.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(fake.deletedIdentifiers == [Self.callAnna.id])
        #expect(Self.current(Self.callAnna, in: fake) == nil)
        #expect(turn.writeResults.last?.text == "Reminder deleted: Call Anna")

        try await turn.undoLast()
        // It comes back as a new Reminder, made from the copy held when it was deleted.
        #expect(fake.createdDrafts == [ReminderDraft(recreating: reminder, listID: Self.zwei.id)])
        let back = try #require(fake.allReminders.first { $0.title == "Call Anna" })
        #expect(back.id != Self.callAnna.id)
        #expect(back.notes == "About the flat")
        #expect(back.dueDate == Self.callAnna.dueDate)
        #expect(back.alarms == Self.callAnna.alarms)
        #expect(back.listID == Self.zwei.id)
        #expect(back.isCompleted == reminder.isCompleted)
        #expect(back.completionDate == reminder.completionDate)
    }

    @Test func renamingAReminderRunsAtOnceAndUndoPutsTheOldTitleBack() async throws {
        let fake = Self.fake([Self.passport])
        let turn = try await Self.turn(
            "Rename the passport reminder to renew passport and visa",
            replies: [
                Self.list(),
                Self.change("reminders_edit", Self.passport, ["new_title": "renew passport and visa", "new_notes": ""]),
                .text("Renamed."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(Self.current(Self.passport, in: fake)?.title == "renew passport and visa")

        try await turn.undoLast()
        #expect(Self.current(Self.passport, in: fake)?.title == "Renew passport")
        #expect(Self.current(Self.passport, in: fake)?.notes == "")
    }

    // MARK: Proposals

    @Test func anAmbiguousTargetBecomesAProposalNamingTheReminderZweiMeans() async throws {
        let fake = Self.fake([Self.callAnna, Self.emailAnna])
        let turn = try await Self.turn(
            "Delete the Anna reminder",
            replies: [Self.list(), Self.change("reminders_delete", Self.callAnna), .text("Which one? I proposed one.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.changes.isEmpty)
        #expect(turn.writeResults.isEmpty)
        let proposal = try #require(turn.proposals.last)
        let write = try #require(proposal.proposal?.writes.first)
        #expect(write.kind == .remindersDelete)
        #expect(write.summary == "Delete Reminder: Call Anna")
        #expect(write.details.contains(ItemDetail(label: "Reminder", value: "Call Anna")))

        guard case .completed = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        #expect(fake.deletedIdentifiers == [Self.callAnna.id])
        #expect(Self.current(Self.emailAnna, in: fake) != nil)
    }

    @Test func aMessageThatDoesNotNameTheReminderBecomesAProposal() async throws {
        let fake = Self.fake([Self.passport, Self.callAnna])
        let turn = try await Self.turn(
            "Move my reminder to Monday",
            replies: [
                Self.list(), Self.reschedule(Self.passport, date: "2026-12-07", dateWords: "to Monday"),
                .text("I think you mean the passport one."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.changes.isEmpty)
        let write = try #require(turn.proposals.last?.proposal?.writes.first)
        #expect(write.kind == .remindersReschedule)
        #expect(write.summary == "Move Reminder: Renew passport to Mon 7 Dec, same time")
    }

    @Test func aReminderOutsideTheZweiListNeedsItsListOrWholeTitleNamed() async throws {
        let fake = Self.fake([Self.dentist, Self.passport])
        let loose = try await Self.turn(
            "Delete the dentist reminder",
            replies: [Self.list(), Self.change("reminders_delete", Self.dentist), .text("Proposed.")],
            fake: fake)
        defer { Task { try? await loose.runner.close() } }
        #expect(fake.changes.isEmpty)
        let write = try #require(loose.proposals.last?.proposal?.writes.first)
        #expect(write.summary == "Delete Reminder: Book the dentist")

        let named = try await Self.turn(
            "Delete the dentist reminder in my Personal list",
            replies: [Self.list(), Self.change("reminders_delete", Self.dentist), .text("Deleted.")],
            fake: fake)
        defer { Task { try? await named.runner.close() } }
        #expect(named.proposals.isEmpty)
        #expect(fake.deletedIdentifiers == [Self.dentist.id])
    }

    @Test func aReminderOutsideTheZweiListNamedByItsWholeTitleChangesAtOnce() async throws {
        let fake = Self.fake([Self.dentist])
        let turn = try await Self.turn(
            "Done with book the dentist",
            replies: [Self.list(), Self.change("reminders_complete", Self.dentist), .text("Done.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        #expect(Self.current(Self.dentist, in: fake)?.isCompleted == true)
    }

    @Test func confirmAcceptsTheSameReminderWithDifferentLocalIdentifiers() async throws {
        let fake = Self.fake([Self.callAnna, Self.emailAnna])
        let turn = try await Self.turn(
            "Delete the Anna reminder",
            replies: [Self.list(), Self.change("reminders_delete", Self.callAnna), .text("Proposed.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }
        let proposal = try #require(turn.proposals.last)

        var onOtherDevice = Self.callAnna
        onOtherDevice.localIdentifier = "other-device-reminder"
        onOtherDevice.listID = "other-device-list"
        fake.upsert(onOtherDevice)

        guard case .completed = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected to confirm the same Reminder on the other device")
            return
        }
        #expect(fake.deletedIdentifiers == [Self.callAnna.id])
    }

    @Test(arguments: [false, true])
    func confirmOnAReminderChangedSinceTheProposalMakesAFreshProposal(notesOnly: Bool) async throws {
        let fake = Self.fake([Self.callAnna, Self.emailAnna])
        let turn = try await Self.turn(
            "Delete the Anna reminder",
            replies: [Self.list(), Self.change("reminders_delete", Self.callAnna), .text("Proposed.")],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }
        let proposal = try #require(turn.proposals.last)

        // Edited in the Reminders app before the Confirm.
        var edited = Self.callAnna
        if notesOnly {
            // EventKit may give both reads the same modification timestamp.
            edited.notes = "Use Anna's new number"
        } else {
            edited.title = "Call Anna back"
            edited.lastModifiedDate = Self.date("2026-12-03T11:00:00Z")
        }
        fake.upsert(edited)

        guard case .targetChanged(let fresh) = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected a fresh Proposal")
            return
        }
        #expect(fake.deletedIdentifiers.isEmpty)
        #expect(fresh.proposal?.supersedes == proposal.id)
        #expect(fresh.proposal?.staleReason != nil)
        #expect(fresh.proposal?.writes.first?.kind == .remindersDelete)

        guard case .completed = try await turn.runner.confirmProposal(fresh.id) else {
            Issue.record("Expected the fresh Proposal to complete")
            return
        }
        #expect(fake.deletedIdentifiers == [Self.callAnna.id])
    }
}
