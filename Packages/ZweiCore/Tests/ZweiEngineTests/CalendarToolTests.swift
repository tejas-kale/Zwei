import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine

/// Google Calendar read tools through the Turn runner: events land in Source as Items folded onto tool cards.
@Suite struct CalendarToolTests {
    @Test func askingAboutCalendarStoresEventsAsItemsAboveReply() async throws {
        let event = CalendarEvent(
            id: "evt-standup",
            summary: "Morning stand-up",
            description: "Quick sync on the single-chat pivot.",
            location: "Zoom",
            start: "2026-12-03T09:00:00Z",
            end: "2026-12-03T09:30:00Z",
            organizer: "Alice <alice@example.com>",
            htmlLink: URL(string: "https://calendar.google.com/calendar/event?eid=evt-standup")!
        )
        let fake = FakeCalendarClient(events: [event])
        let fixedNow = ISO8601DateFormatter().date(from: "2026-12-02T00:00:00Z")!
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("calendar_list_events", [
                "time_min": "2026-12-03T00:00:00Z",
                "time_max": "2026-12-04T00:00:00Z",
                "query": "",
            ]),
            .text("You have Morning stand-up at 09:00 UTC on Zoom.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini],
            tools: CalendarTools.tools(client: fake, now: { fixedNow })
        )

        let message = try await harness.engine.send("What's on my calendar tomorrow?")
        let reply = try await harness.settledReply(number: 1)

        #expect(reply.text == "You have Morning stand-up at 09:00 UTC on Zoom.")
        #expect(fake.listCalls.count == 1)

        // Source order: message -> toolCall -> item -> reply.
        let entries = try harness.source.newest(20)
        #expect(entries.map(\.kind) == [.message, .toolCall, .item, .reply])

        let toolCall = entries[1]
        let itemEntry = entries[2]
        #expect(toolCall.target == message.id)
        #expect(toolCall.toolCall?.toolName == "calendar_list_events")
        #expect(itemEntry.target == toolCall.id)
        #expect(itemEntry.item?.service == .calendar)
        #expect(itemEntry.item?.kind == .event)
        #expect(itemEntry.item?.serviceID == "evt-standup")
        #expect(itemEntry.item?.title == "Morning stand-up")

        // ChatTimeline folds the event Item card onto its tool call above the reply.
        let timeline = ChatTimeline(entries)
        #expect(timeline.entries.map(\.id) == [message.id, toolCall.id, reply.id])
        #expect(timeline.items(for: toolCall.id).map(\.id) == [itemEntry.id])

        // Full event text is stored once and searchable via FTS5.
        let hits = try harness.source.search("\"single-chat\" pivot", limit: 5)
        #expect(hits.contains { $0.id == itemEntry.id })
    }
}
