import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// Reminders Zwei offers unasked: a dated commitment of the user's in a Turn, or one a Run spots in an email, becomes
/// a Proposal and never a Reminder set at once. Asserted on Source (Proposals, Posts and their state) and on what the
/// fake Reminders client received.
@Suite struct RemindersSuggestionTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    /// Thursday 3 December 2026, midday.
    private static let now = date("2026-12-03T12:00:00Z")
    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")
    private static let settings = RemindersWriteSettings(timeZone: RemindersSuggestionTests.utc)

    static let annasEmail = GmailMessage(
        id: "msg-draft",
        threadID: "thr-draft",
        sender: "Anna <anna@example.com>",
        subject: "The draft",
        date: "Wed, 2 Dec 2026 17:00:00 +0000",
        body: "Could you send me the draft by Thursday?")

    private static func create(
        _ title: String, date: String, time: String = "", dateWords: String = "", timeWords: String = "",
        notes: String = "", sourceItem: String = "", suggested: Bool
    ) -> ScriptedReply {
        .toolCall(
            "reminders_create",
            [
                "title": title, "due_date": date, "due_time": time, "date_words": dateWords, "time_words": timeWords,
                "list": "", "notes": notes, "source_item": sourceItem, "repeat_rule": "", "repeat_words": "",
                "suggested": suggested ? "yes" : "",
            ])
    }

    private struct Chat {
        let runner: TurnRunner
        let source: SourceStore

        var entries: [SourceEntry] { (try? source.newest(100)) ?? [] }
        var messages: [SourceEntry] { entries.filter { $0.kind == .message } }
        var proposals: [SourceEntry] { entries.filter { $0.kind == .proposal } }
        var writeResults: [SourceEntry] { entries.filter { $0.kind == .writeResult } }

        /// Sends `message` and waits for its Turn to end.
        func send(_ message: String) async throws {
            let runner = runner
            let source = source
            let repliesBefore = entries.filter { $0.kind == .reply }.count
            _ = try await runner.send(message)
            _ = try await eventually(.seconds(10)) {
                try source.newest(100).filter { $0.kind == .reply }.count > repliesBefore ? true : nil
            }
            _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        }
    }

    private static func chat(
        replies: [ScriptedReply], registry: WriteToolRegistry, source: SourceStore? = nil
    ) async throws -> Chat {
        let gemini = ScriptedProvider.gemini()
        for reply in replies { gemini.script(reply) }
        let source = try source ?? SourceStore.open(at: nil, device: EngineHarness.device)
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), writeRegistry: registry,
                clock: { RemindersSuggestionTests.now }))
        return Chat(runner: runner, source: source)
    }

    // MARK: In a Turn

    @Test func aDatedCommitmentInTheChatEndsInAProposalAndIsSetOnlyOnConfirm() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let chat = try await Self.chat(
            replies: [
                Self.create(
                    "send Ben the draft", date: "2026-12-10", dateWords: "by Thursday",
                    notes: "From the Chat: promised Ben the draft", suggested: true),
                .text("Shall I set a Reminder for Thursday?"),
            ],
            registry: WriteToolRegistry(reminders: fake, remindersSettings: { Self.settings }))
        defer { Task { try? await chat.runner.close() } }
        try await chat.send("I'll send Ben the draft by Thursday")

        #expect(fake.createdDrafts.isEmpty)
        #expect(chat.writeResults.isEmpty)
        let proposal = try #require(chat.proposals.last)
        #expect(proposal.proposal?.writes.map(\.toolName) == ["reminders_create"])
        #expect(proposal.proposal?.writes.first?.details.contains(ItemDetail(label: "Reminder", value: "Suggested by Zwei")) == true)

        guard case .completed = try await chat.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let draft = try #require(fake.createdDrafts.first)
        #expect(fake.createdDrafts.count == 1)
        #expect(draft.title == "send Ben the draft")
        // A date alone: the default nudge time.
        #expect(draft.dueDate == Self.date("2026-12-10T09:00:00Z"))
        // It links back to the message it came from.
        let message = try #require(chat.messages.first)
        #expect(draft.url == ZweiLink.entry(message.id).url)
    }

    @Test func aSuggestionWaitsForAProposalEvenWhenTheMessagesWordsWouldSetItAtOnce() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let chat = try await Self.chat(
            replies: [
                // Asked for: set at once.
                Self.create(
                    "call Anna", date: "2026-12-04", time: "09:00", dateWords: "on Friday", timeWords: "at 9",
                    suggested: false),
                // Offered: the message names it and gives its date and time, but the user did not ask.
                Self.create(
                    "send Ben the draft", date: "2026-12-10", time: "10:00", dateWords: "by Thursday",
                    timeWords: "at 10", suggested: true),
                .text("Set the Anna one; shall I set one for Ben's draft too?"),
            ],
            registry: WriteToolRegistry(reminders: fake, remindersSettings: { Self.settings }))
        defer { Task { try? await chat.runner.close() } }
        try await chat.send("Remind me to call Anna on Friday at 9, and I need to send Ben the draft by Thursday at 10")

        #expect(fake.createdDrafts.map(\.title) == ["call Anna"])
        let proposal = try #require(chat.proposals.last)
        #expect(chat.proposals.count == 1)
        #expect(proposal.proposal?.writes.map(\.arguments["title"]) == ["send Ben the draft"])
    }

    @Test func aSuggestionJoinsTheTurnsOtherWritesInOneProposal() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let gmailWrite = FakeGmailWriteClient()
        let chat = try await Self.chat(
            replies: [
                Self.create("send Ben the draft", date: "2026-12-10", dateWords: "by Thursday", suggested: true),
                .toolCall(
                    "gmail_send_email",
                    [
                        "to": "ben@example.com", "subject": "The draft",
                        "body": "Hi Ben, you'll have the draft by Thursday.", "reply_to_message_id": "",
                        "thread_id": "",
                    ]),
                .text("Here's the email to Ben and a Reminder for Thursday."),
            ],
            registry: WriteToolRegistry(gmail: gmailWrite, reminders: fake, remindersSettings: { Self.settings }))
        defer { Task { try? await chat.runner.close() } }
        try await chat.send("Email ben@example.com that I'll send him the draft by Thursday")

        #expect(fake.createdDrafts.isEmpty)
        #expect(gmailWrite.sentMessages.isEmpty)
        #expect(chat.proposals.count == 1)
        let proposal = try #require(chat.proposals.last)
        #expect(proposal.proposal?.writes.map(\.toolName) == ["reminders_create", "gmail_send_email"])

        // All or nothing: one Confirm makes both.
        guard case .completed = try await chat.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        #expect(fake.createdDrafts.map(\.title) == ["send Ben the draft"])
        #expect(gmailWrite.sentMessages.map(\.to) == ["ben@example.com"])
    }

    @Test func aRevisingReplyReplacesTheSuggestedReminder() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let chat = try await Self.chat(
            replies: [
                Self.create("send Ben the draft", date: "2026-12-10", dateWords: "by Thursday", suggested: true),
                .text("Shall I set a Reminder for Thursday?"),
                Self.create("send Ben the draft", date: "2026-12-09", dateWords: "Wednesday", suggested: true),
                .text("Wednesday it is, once you confirm."),
            ],
            registry: WriteToolRegistry(reminders: fake, remindersSettings: { Self.settings }))
        defer { Task { try? await chat.runner.close() } }
        try await chat.send("I'll send Ben the draft by Thursday")
        let first = try #require(chat.proposals.last)
        try await chat.send("Make it Wednesday")

        #expect(fake.createdDrafts.isEmpty)
        let revised = try #require(chat.proposals.last)
        #expect(revised.id != first.id)
        #expect(revised.proposal?.supersedes == first.id)
        let timeline = ChatTimeline(chat.entries)
        #expect(timeline.proposalState(for: first.id) == .superseded(by: revised.id))
        #expect(timeline.openProposals.map(\.id) == [revised.id])

        guard case .completed = try await chat.runner.confirmProposal(revised.id) else {
            Issue.record("Expected the revised Proposal to complete")
            return
        }
        #expect(fake.createdDrafts.map(\.dueDate) == [Self.date("2026-12-09T09:00:00Z")])
    }

    // MARK: In a Run

    final class Clock: Sendable {
        let now: Mutex<Date>
        init(_ start: Date) { now = Mutex(start) }
        func read() -> Date { now.withLock { $0 } }
        func set(_ date: Date) { now.withLock { $0 = date } }
    }

    @Test func aRunsPostEndsWithTheSuggestedReminderLinkedToTheEmailAndConfirmingAcknowledgesIt() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let clock = Clock(Self.date("2026-12-02T09:00:00Z"))
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"), clock: clock.read)
        let workflow = Workflow(
            id: "commitments", name: "Inbox commitments", prompt: "Look through my new email for anything I owe.",
            schedule: WorkflowSchedule(hour: 8, minute: 0), connectors: ["gmail", "reminders"])
        let draftEntry = try source.append(
            NewEntry(kind: .workflowDraft, text: workflow.name, workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draftEntry.id, text: "Confirmed"))

        let fake = FakeRemindersClient(lists: [Self.personal])
        let registry = WriteToolRegistry(reminders: fake, remindersSettings: { Self.settings })
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("gmail_read_message", ["message_id": "msg-draft"]),
            Self.create(
                "send Anna the draft", date: "2026-12-03",
                notes: "From Anna's email of 2 Dec: wants the draft by Thursday", sourceItem: "msg-draft",
                suggested: true),
            .text("Anna wants the draft by Thursday; I suggest a Reminder."))
        let runner = WorkflowRunner(
            WorkflowRunner.Configuration(
                source: source, cloud: InMemoryMemoryCloudDatabase(), providers: .scripted([gemini]),
                router: ScriptedRouter(default: .lite),
                tools: GmailTools.tools(client: FakeGmailClient(messages: [Self.annasEmail])),
                writeRegistry: registry, calendar: calendar, clock: clock.read))
        clock.set(Self.date("2026-12-03T08:00:00Z"))
        _ = await runner.runDue()

        #expect(fake.createdDrafts.isEmpty)
        let entries = try source.newest(200)
        let post = try #require(entries.first { $0.kind == .post })
        let proposal = try #require(entries.first { $0.kind == .proposal })
        #expect(proposal.target == post.id)
        let write = try #require(proposal.proposal?.writes.first)
        #expect(proposal.proposal?.writes.count == 1)
        #expect(write.toolName == "reminders_create")
        let email = try #require(entries.first { $0.kind == .item }?.item)
        let link = try #require(email.url)
        #expect(write.arguments["url"] == link.absoluteString)

        // Confirming from the Chat sets it, linked to the email, and acknowledges the Post.
        let chat = try await Self.chat(replies: [], registry: registry, source: source)
        defer { Task { try? await chat.runner.close() } }
        guard case .completed = try await chat.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let draft = try #require(fake.createdDrafts.first)
        #expect(draft.url == link)
        #expect(draft.notes == "\(link.absoluteString)\nFrom Anna's email of 2 Dec: wants the draft by Thursday")
        #expect(ChatTimeline(try source.newest(200)).postState(for: post.id) == .acknowledged)
    }
}
