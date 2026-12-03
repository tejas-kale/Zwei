import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Every Reminder Zwei creates says where it came from: the notes hold the origin link and one line of context, and
/// the URL field holds the same link. From the Chat the link is a `zwei://` link to the Turn's message; from an email
/// read in the Turn it is the email's own link. Asserted on what the fake Reminders client received.
@Suite struct RemindersLinkBackTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    /// Thursday 3 December 2026, midday.
    private static let now = date("2026-12-03T12:00:00Z")
    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")

    static let annasEmail = GmailMessage(
        id: "msg-draft",
        threadID: "thr-draft",
        sender: "Anna <anna@example.com>",
        subject: "The draft",
        date: "Wed, 2 Dec 2026 17:00:00 +0000",
        body: "Could you send me the draft by Thursday?")

    private struct Turn {
        let runner: TurnRunner
        let source: SourceStore

        var entries: [SourceEntry] { (try? source.newest(100)) ?? [] }
        var message: SourceEntry? { entries.first { $0.kind == .message } }
        var proposals: [SourceEntry] { entries.filter { $0.kind == .proposal } }
    }

    private static func turn(
        _ message: String, replies: [ScriptedReply], fake: FakeRemindersClient, tools: [ChatTool] = []
    ) async throws -> Turn {
        let gemini = ScriptedProvider.gemini()
        for reply in replies { gemini.script(reply) }
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let registry = WriteToolRegistry(
            reminders: fake, remindersSettings: { RemindersWriteSettings(timeZone: RemindersLinkBackTests.utc) })
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), tools: tools, writeRegistry: registry,
                clock: { RemindersLinkBackTests.now }))
        _ = try await runner.send(message)
        _ = try await eventually(.seconds(10)) { try source.newest(50).last { $0.kind == .reply } }
        _ = try await eventually(.seconds(10)) { await runner.inFlight == nil ? true : nil }
        return Turn(runner: runner, source: source)
    }

    private static func create(
        _ title: String, date: String, time: String, dateWords: String, timeWords: String, notes: String,
        sourceItem: String = ""
    ) -> ScriptedReply {
        .toolCall(
            "reminders_create",
            [
                "title": title, "due_date": date, "due_time": time, "date_words": dateWords, "time_words": timeWords,
                "list": "", "notes": notes, "source_item": sourceItem, "repeat_rule": "", "repeat_words": "",
                "suggested": "",
            ])
    }

    @Test func aReminderFromTheChatLinksBackToTheTurnsMessage() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to call Anna on Friday at 9, before her trip",
            replies: [
                Self.create(
                    "call Anna", date: "2026-12-04", time: "09:00", dateWords: "on Friday", timeWords: "at 9",
                    notes: "From the Chat: before her trip"),
                .text("Set."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let message = try #require(turn.message)
        let link = ZweiLink.entry(message.id).url
        let draft = try #require(fake.createdDrafts.first)
        #expect(draft.url == link)
        #expect(draft.notes == "\(link.absoluteString)\nFrom the Chat: before her trip")
        #expect(ZweiLink(url: try #require(draft.url)) == .entry(message.id))
    }

    @Test func aProposedReminderKeepsItsLinkBackThroughConfirm() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let turn = try await Self.turn(
            "Remind me to renew the passport",
            replies: [
                Self.create(
                    "renew the passport", date: "2026-12-05", time: "", dateWords: "", timeWords: "", notes: ""),
                .text("I suggest Saturday; confirm to set it."),
            ],
            fake: fake)
        defer { Task { try? await turn.runner.close() } }

        #expect(fake.createdDrafts.isEmpty)
        let proposal = try #require(turn.proposals.last)
        guard case .completed = try await turn.runner.confirmProposal(proposal.id) else {
            Issue.record("Expected the Proposal to complete")
            return
        }
        let message = try #require(turn.message)
        let link = ZweiLink.entry(message.id).url
        let draft = try #require(fake.createdDrafts.first)
        #expect(draft.url == link)
        // No context from the model: a plain line still says where it came from.
        #expect(draft.notes == "\(link.absoluteString)\nFrom the Chat")
    }

    @Test func aReminderFromAnEmailReadInTheTurnCarriesTheEmailsLink() async throws {
        let fake = FakeRemindersClient(lists: [Self.personal])
        let gmail = FakeGmailClient(messages: [Self.annasEmail])
        let turn = try await Self.turn(
            "Remind me to send Anna the draft on Thursday at 10",
            replies: [
                .toolCall("gmail_read_message", ["message_id": "msg-draft"]),
                Self.create(
                    "send Anna the draft", date: "2026-12-10", time: "10:00", dateWords: "on Thursday",
                    timeWords: "at 10", notes: "From Anna's email of 2 Dec: wants the draft by Thursday",
                    sourceItem: "msg-draft"),
                .text("Set for Thursday at 10."),
            ],
            fake: fake,
            tools: GmailTools.tools(client: gmail))
        defer { Task { try? await turn.runner.close() } }

        #expect(turn.proposals.isEmpty)
        let email = try #require(turn.entries.first { $0.kind == .item }?.item)
        let link = try #require(email.url)
        #expect(link.absoluteString.hasPrefix("https://mail.google.com/"))
        let draft = try #require(fake.createdDrafts.first)
        #expect(draft.url == link)
        #expect(draft.notes == "\(link.absoluteString)\nFrom Anna's email of 2 Dec: wants the draft by Thursday")
    }
}
