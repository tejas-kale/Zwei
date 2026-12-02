import Foundation
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct WatchPreviewTests {
    @Test func githubPreviewSupportsNotificationsAllParameterAndRejectsUnknownFilters() async throws {
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"PullRequest","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let poller = WatchPoller(github: github)
        let result = try await poller.preview(WatchSpec(service: "github", sentence: "Notifications", filter: "all:true"))
        #expect(result.map(\.title) == ["Review"])
        await #expect(throws: (any Error).self) {
            _ = try await poller.preview(WatchSpec(service: "github", sentence: "Notifications", filter: "reason:mention"))
        }
    }

    @Test func calendarPollUsesSyncTokenAndMatchesTheServiceQuery() async throws {
        let calendar = FakeCalendarClient(events: [
            CalendarEvent(id: "1", summary: "Budget meeting", start: "2026-01-01", end: "2026-01-01", updated: "v1"),
            CalendarEvent(id: "2", summary: "Dentist", start: "2026-01-02", end: "2026-01-02", updated: "v1")
        ])
        let poller = WatchPoller(calendar: calendar)
        let watch = WatchSpec(service: "calendar", sentence: "Budget", filter: "budget")
        let first = try await poller.poll(watch, cursor: nil)
        #expect(first.items.map(\.serviceID) == ["1"])
        calendar.upsert(CalendarEvent(id: "1", summary: "Budget meeting", start: "2026-01-01", end: "2026-01-01", updated: "v2"))
        let next = try await poller.poll(watch, cursor: first.cursor)
        #expect(next.items.map(\.serviceID) == ["1"])
        #expect(next.items.first?.fullText != first.items.first?.fullText)
    }

    @Test func calendarPreviewUsesCalendarFreeTextQuery() async throws {
        let calendar = FakeCalendarClient(events: [
            CalendarEvent(id: "1", summary: "Budget meeting", start: "2026-01-01", end: "2026-01-01", updated: "2026-01-01T00:00:00Z"),
            CalendarEvent(id: "2", summary: "Dentist", start: "2026-01-02", end: "2026-01-02"),
            CalendarEvent(id: "3", summary: "Budget review", start: "2026-01-03", end: "2026-01-03", updated: "2026-01-02T00:00:00Z")
        ])
        let preview = try await WatchPoller(calendar: calendar).preview(WatchSpec(service: "calendar", sentence: "Budget events", filter: "budget"))
        #expect(preview.map(\.title) == ["Budget review", "Budget meeting"])
    }

    @Test func gmailPreviewUsesServiceFilterAndShowsMatchingItems() async throws {
        let gmail = FakeGmailClient(messages: [
            GmailMessage(id: "1", threadID: "t1", sender: "anna@example.com", subject: "Hello", date: "today", body: "Hi"),
            GmailMessage(id: "2", threadID: "t2", sender: "bob@example.com", subject: "Other", date: "today", body: "Hi")
        ])
        let preview = try await WatchPoller(gmail: gmail).preview(WatchSpec(service: "gmail", sentence: "Anna's emails", filter: "from:anna"))
        #expect(preview.map(\.title) == ["Hello"])
        #expect(gmail.searchQueries == ["from:anna"])
    }
}
