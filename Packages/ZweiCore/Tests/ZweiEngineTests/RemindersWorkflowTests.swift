import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// Workflows that use Reminders: a Schedule's Run reads them and Posts, ending with a Proposal to reschedule; a
/// Workflow without the connector gets no Reminders tools; Reminders can be a Workflow's connector but not its Watch.
/// Asserted on Source (Posts, Items, Proposals), Activity and what the fake Reminders client received.
@Suite struct RemindersWorkflowTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    private static let zwei = RemindersList(id: "list-zwei", title: "Zwei", accountTitle: "iCloud")
    private static let settings = RemindersWriteSettings(zweiListID: zwei.id, zweiListTitle: zwei.title, timeZone: utc)

    /// Overdue since Tuesday.
    private static let passport = Reminder(
        externalIdentifier: "ext-passport", title: "Renew the passport", dueDate: date("2026-12-01T09:00:00Z"),
        alarms: [.at(date("2026-12-01T09:00:00Z"))], listID: zwei.id, listTitle: zwei.title,
        lastModifiedDate: date("2026-11-30T10:00:00Z"))
    /// Due on the Run's day, Thursday 3 December.
    private static let callAnna = Reminder(
        externalIdentifier: "ext-call-anna", title: "Call Anna", dueDate: date("2026-12-03T16:00:00Z"),
        alarms: [.at(date("2026-12-03T16:00:00Z"))], listID: zwei.id, listTitle: zwei.title,
        lastModifiedDate: date("2026-11-30T10:00:00Z"))
    /// Due tomorrow: not part of the Post.
    private static let cleaner = Reminder(
        externalIdentifier: "ext-cleaner", title: "Pay the cleaner", dueDate: date("2026-12-04T10:00:00Z"),
        listID: zwei.id, listTitle: zwei.title, lastModifiedDate: date("2026-11-30T10:00:00Z"))

    final class Clock: Sendable {
        let now: Mutex<Date>
        init(_ start: Date) { now = Mutex(start) }
        func read() -> Date { now.withLock { $0 } }
        func set(_ date: Date) { now.withLock { $0 = date } }
    }

    private struct Setup {
        let source: SourceStore
        let activity: ActivityStore
        let fake: FakeRemindersClient
        let registry: WriteToolRegistry
        let gemini: ScriptedProvider
        let clock: Clock
        let runner: WorkflowRunner
    }

    /// A confirmed daily 08:00 Workflow with `connectors`, and a runner offered the Gmail and Reminders tools.
    private static func setUp(connectors: [String]) throws -> Setup {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let clock = Clock(date("2026-12-02T09:00:00Z"))
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"), clock: clock.read)
        let workflow = Workflow(
            id: "due-today", name: "Due today",
            prompt: "Post what's overdue or due today in my Reminders, and offer to reschedule anything overdue.",
            schedule: WorkflowSchedule(hour: 8, minute: 0), connectors: connectors)
        let draft = try source.append(
            NewEntry(kind: .workflowDraft, text: workflow.name, workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))

        let fake = FakeRemindersClient(lists: [zwei], reminders: [passport, callAnna, cleaner])
        let registry = WriteToolRegistry(reminders: fake, remindersSettings: { settings })
        let activity = try ActivityStore.open(at: nil, device: DeviceID("mac"))
        let gemini = ScriptedProvider.gemini()
        let runner = WorkflowRunner(
            WorkflowRunner.Configuration(
                source: source, cloud: InMemoryMemoryCloudDatabase(), providers: .scripted([gemini]),
                router: ScriptedRouter(default: .lite),
                tools: GmailTools.tools(client: FakeGmailClient()) + RemindersTools.tools(client: fake, timeZone: utc),
                writeRegistry: registry, activity: activity, calendar: calendar, clock: clock.read))
        return Setup(
            source: source, activity: activity, fake: fake, registry: registry, gemini: gemini, clock: clock,
            runner: runner)
    }

    private static let listDueByToday = ScriptedReply.toolCall(
        "reminders_list", ["list": "", "status": "", "due_start": "", "due_end": "2026-12-03"])

    private static let reschedulePassport = ScriptedReply.toolCall(
        "reminders_reschedule",
        [
            "reminder_id": passport.id, "title": passport.title, "due_date": "2026-12-04", "due_time": "",
            "date_words": "", "time_words": "",
        ])

    @Test func aDailyScheduleReadsOverdueAndDueTodayRemindersAndPostsWithARescheduleProposal() async throws {
        let setup = try Self.setUp(connectors: ["reminders"])
        setup.gemini.script(
            Self.listDueByToday,
            Self.reschedulePassport,
            .text("Overdue: Renew the passport (since Tue 09:00). Due today: Call Anna at 16:00. I propose moving the passport to Friday."))
        setup.clock.set(Self.date("2026-12-03T08:00:00Z"))
        _ = await setup.runner.runDue()

        // Nothing changed in Reminders during the Run.
        #expect(setup.fake.changes.isEmpty)
        let entries = try setup.source.newest(200)
        let post = try #require(entries.first { $0.kind == .post })
        #expect(post.text.contains("Renew the passport"))
        #expect(post.text.contains("Call Anna"))

        // The read became Items: the overdue and the due-today Reminders, not tomorrow's.
        let items = entries.compactMap(\.item).filter { $0.service == .reminders }
        #expect(Set(items.map(\.title)) == ["Renew the passport", "Call Anna"])
        #expect(items.allSatisfy { $0.kind == .reminder })

        // The Post ends with one Proposal: moving the passport, for the user to Confirm.
        let proposal = try #require(entries.first { $0.kind == .proposal })
        #expect(proposal.target == post.id)
        let write = try #require(proposal.proposal?.writes.first)
        #expect(proposal.proposal?.writes.count == 1)
        #expect(write.toolName == "reminders_reschedule")
        #expect(write.kind == .remindersReschedule)
        #expect(write.arguments["reminder_id"] == Self.passport.id)
        #expect(!entries.contains { $0.kind == .writeResult })

        // The read is a Call of the Run for Reminders, at no quota cost.
        let connectorCalls = try setup.activity.calls(forRun: post.id.description).filter {
            $0.kind.connectorService != nil
        }
        #expect(connectorCalls.map(\.kind) == [.connector(service: "reminders", operation: "reminders_list")])
        #expect(connectorCalls.map(\.quotaCost) == [0])
        #expect(connectorCalls.map(\.outcome) == [.succeeded])

        // Confirming from the Chat moves it, keeping its time of day.
        let gemini = ScriptedProvider.gemini()
        let chat = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: setup.source, providers: .scripted([gemini]), writeRegistry: setup.registry,
                clock: setup.clock.read))
        defer { Task { try? await chat.close() } }
        guard case .completed = try await chat.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let moves = setup.fake.changes.compactMap { call -> (String, Date?)? in
            if case .rescheduleReminder(let identifier, let dueDate, _, _) = call { return (identifier, dueDate) }
            return nil
        }
        #expect(moves.map(\.0) == [Self.passport.id])
        #expect(moves.map(\.1) == [Self.date("2026-12-04T09:00:00Z")])
        #expect(ChatTimeline(try setup.source.newest(200)).postState(for: post.id) == .acknowledged)
    }

    @Test func aWorkflowWithoutRemindersIsNotGivenTheRemindersTools() async throws {
        let setup = try Self.setUp(connectors: ["gmail"])
        setup.gemini.script(
            Self.listDueByToday,
            Self.reschedulePassport,
            .text("Nothing from Reminders."))
        setup.clock.set(Self.date("2026-12-03T08:00:00Z"))
        _ = await setup.runner.runDue()

        #expect(setup.fake.calls.isEmpty)
        let entries = try setup.source.newest(200)
        #expect(entries.contains { $0.kind == .post })
        #expect(!entries.contains { $0.item?.service == .reminders })
        #expect(!entries.contains { $0.kind == .proposal })
        #expect(try setup.activity.calls(matching: ActivityFilter()).allSatisfy { $0.kind.connectorService != "reminders" })
    }

    // MARK: Making the Workflow

    @Test func remindersIsAcceptedAsAWorkflowConnector() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(
                "draft_workflow",
                [
                    "workflow_id": "new", "name": "Due today",
                    "prompt": "Post what's overdue or due today, and offer to reschedule.", "time": "08:00",
                    "days": "daily", "connectors": "reminders", "brain": "auto",
                ]),
            .text("Here is the Workflow; confirm it to start."))
        let harness = try await EngineHarness.make(
            providers: [gemini], source: source, tools: WorkflowTools.make(source: source))
        _ = try await harness.engine.send("Every morning at 8, tell me what's overdue or due today")
        _ = try await harness.settledReply()

        let catalog = WorkflowCatalog(try source.entries(ofKinds: WorkflowTools.catalogKinds))
        let draft = try #require(catalog.openDrafts.first)
        let drafted = try #require(draft.workflow?.workflow)
        #expect(drafted.connectors == ["reminders"])
        #expect(drafted.schedule == WorkflowSchedule(hour: 8, minute: 0))
        #expect(draft.text.contains("reads reminders"))
    }

    @Test func remindersCannotBeAWatchSource() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(
                "draft_watch",
                [
                    "workflow_id": "new", "name": "Due Reminders", "prompt": "Tell me when a Reminder falls due",
                    "service": "reminders", "sentence": "Reminders falling due", "filter": "",
                    "connectors": "reminders", "brain": "auto",
                ]),
            .text("Reminders can't be watched; their own alarms will nudge you."))
        let harness = try await EngineHarness.make(
            providers: [gemini], source: source,
            tools: WorkflowTools.make(source: source, watchPoller: WatchPoller(gmail: FakeGmailClient())))
        _ = try await harness.engine.send("Post whenever a Reminder falls due")
        _ = try await harness.settledReply()

        #expect(try source.entries(ofKinds: WorkflowTools.catalogKinds).isEmpty)
        #expect(gemini.requests.last?.toolResults.contains { $0.contains("Reminders cannot be") } == true)
    }
}
