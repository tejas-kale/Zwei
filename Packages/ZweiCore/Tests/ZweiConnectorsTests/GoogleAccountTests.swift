import Foundation
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct GoogleAccountTests {
    private let personal = "personal@example.com"
    private let work = "work@example.com"

    @Test func readsBothAccountsByDefaultAndLooksUpTheRequestedAccount() async throws {
        let homeMail = gmail(subject: "Personal email")
        let workMail = gmail(subject: "Work email")
        let homeCalendar = calendar(title: "Personal event")
        let workCalendar = calendar(title: "Work event")
        let accounts = [
            GoogleConnectorAccount(email: personal, gmail: homeMail, calendar: homeCalendar),
            GoogleConnectorAccount(email: work, gmail: workMail, calendar: workCalendar),
        ]
        let tools = GoogleReadTools.make(gmail: homeMail, calendar: homeCalendar, accounts: { accounts })
        let context = ToolContext(turn: EntryID())
        let search = try #require(tools.first { $0.name == "gmail_search" })
        let list = try #require(tools.first { $0.name == "calendar_list_events" })
        let read = try #require(tools.first { $0.name == "gmail_read_message" })
        let mail = try await search.execute(["query": ""], context)
        let events = try await list.execute(["time_min": "2026-12-01", "time_max": "2026-12-31"], context)
        #expect(mail.items.map(\.title) == ["Personal email", "Work email"])
        #expect(events.items.map(\.title) == ["Personal event", "Work event"])
        #expect(Set(mail.items.map(\.serviceID)).count == 2)
        #expect(Set(events.items.map(\.serviceID)).count == 2)
        #expect(mail.items[1].details.contains(ItemDetail(label: "Google account", value: work)))
        await #expect(throws: GoogleAccountError.self) {
            _ = try await read.execute(["message_id": "shared-id"], context)
        }
        let one = try await read.execute(["account": work, "message_id": "shared-id"], context)
        #expect(one.items.map(\.title) == ["Work email"])
        #expect(homeMail.readMessageIDs.isEmpty)
    }

    @Test func calendarWatchKeepsOneCursorPerAccountAndAcceptsAnAccountFilter() async throws {
        let home = calendar(title: "Personal event")
        let office = calendar(title: "Work event")
        let accounts = [
            GoogleConnectorAccount(email: personal, calendar: home, keepsLegacyIDs: true),
            GoogleConnectorAccount(email: work, calendar: office),
        ]
        let poller = WatchPoller(googleAccounts: { accounts })
        let all = WatchSpec(service: "calendar", sentence: "All events", filter: "")
        let legacy = try await home.syncEvents(syncToken: nil)
        let first = try await poller.poll(all, cursor: legacy.nextSyncToken)
        #expect(home.syncCalls.last?.syncToken == legacy.nextSyncToken)
        #expect(office.syncCalls.last?.syncToken == nil)
        #expect(first.items.map(\.title) == ["Work event"])
        let second = try await poller.poll(all, cursor: first.cursor)
        #expect(office.syncCalls.last?.syncToken != nil)
        #expect(second.items.isEmpty)
        let onlyWork = WatchSpec(service: "calendar", sentence: "Work events", filter: "", account: work)
        #expect(try await poller.preview(onlyWork).map(\.title) == ["Work event"])
    }

    @Test func confirmedWritesAndUndoRetainTheChosenAccount() async throws {
        let home = FakeGmailWriteClient(labelsByMessage: ["shared-id": ["INBOX"]])
        let office = FakeGmailWriteClient(labelsByMessage: ["shared-id": ["INBOX"]])
        let accounts = [
            GoogleConnectorAccount(email: personal, keepsLegacyIDs: true, gmailWrites: home),
            GoogleConnectorAccount(email: work, gmailWrites: office),
        ]
        let registry = WriteToolRegistry(gmail: home, googleAccounts: { accounts })
        let operation = WriteOperation(service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
                                       arguments: ["message_id": "shared-id", "account": work], summary: "Archive")
        let result = await registry.execute(operation)
        #expect(result.succeeded)
        #expect(home.labelChanges.isEmpty)
        #expect(office.labels(for: "shared-id").isEmpty)
        try await registry.executeUndo(try #require(result.undo))
        #expect(office.labels(for: "shared-id") == ["INBOX"])
        #expect(home.labelChanges.isEmpty)
    }

    private func gmail(subject: String) -> FakeGmailClient {
        FakeGmailClient(messages: [
            GmailMessage(id: "shared-id", threadID: "thread", sender: "sender@example.com",
                         subject: subject, date: "2026-12-04", body: subject)
        ])
    }

    private func calendar(title: String) -> FakeCalendarClient {
        FakeCalendarClient(events: [
            CalendarEvent(id: "shared-id", summary: title, start: "2026-12-04T10:00:00Z", end: "2026-12-04T11:00:00Z")
        ])
    }
}
