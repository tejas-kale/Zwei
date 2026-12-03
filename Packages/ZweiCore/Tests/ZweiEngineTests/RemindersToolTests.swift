import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Apple Reminders read tools through the Turn runner: Reminders land in Source as Items folded onto tool cards, and
/// every Reminders read is a Call in Activity.
@Suite struct RemindersToolTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private static let personal = RemindersList(id: "list-personal", title: "Reminders", accountTitle: "iCloud")
    private static let shopping = RemindersList(id: "list-shopping", title: "Shopping", accountTitle: "iCloud")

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
    private static let milk = Reminder(
        externalIdentifier: "ext-milk",
        localIdentifier: "local-milk",
        title: "Buy oat milk",
        dueDate: date("2026-12-03T00:00:00Z"),
        dueIncludesTime: false,
        listID: shopping.id,
        listTitle: shopping.title,
        lastModifiedDate: date("2026-12-02T08:00:00Z")
    )
    private static let cleaner = Reminder(
        externalIdentifier: "ext-cleaner",
        localIdentifier: "local-cleaner",
        title: "Pay the cleaner",
        dueDate: date("2026-12-07T10:00:00Z"),
        recurrence: ReminderRecurrence(
            frequency: .monthly, daysOfTheWeek: [.init(weekday: 2, weekNumber: 1)]),
        listID: personal.id,
        listTitle: personal.title,
        lastModifiedDate: date("2026-11-02T10:00:00Z")
    )
    /// Completed: a "what's due" read leaves it out.
    private static let doneCall = Reminder(
        externalIdentifier: "ext-anna",
        localIdentifier: "local-anna",
        title: "Call Anna back",
        dueDate: date("2026-12-05T16:00:00Z"),
        listID: personal.id,
        listTitle: personal.title,
        isCompleted: true,
        completionDate: date("2026-12-02T16:05:00Z"),
        lastModifiedDate: date("2026-12-02T16:05:00Z")
    )
    /// Due outside the week asked about.
    private static let taxes = Reminder(
        externalIdentifier: "ext-taxes",
        title: "File the tax return",
        dueDate: date("2027-01-31T09:00:00Z"),
        listID: personal.id,
        listTitle: personal.title
    )

    private static func fake() -> FakeRemindersClient {
        FakeRemindersClient(lists: [personal, shopping], reminders: [passport, milk, cleaner, doneCall, taxes])
    }

    @Test func askingWhatIsDueReadsEveryListAndStoresRemindersAsItemsAboveReply() async throws {
        let fake = Self.fake()
        let activity = try ActivityStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("reminders_list", [
                "list": "",
                "status": "",
                "due_start": "",
                "due_end": "2026-12-09",
            ]),
            .text("Oat milk today, the passport tomorrow at 09:00 and the cleaner on Monday.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini],
            tools: RemindersTools.tools(client: fake, timeZone: Self.utc),
            activity: activity
        )

        let message = try await harness.engine.send("What's due this week?")
        let reply = try await harness.settledReply(number: 1)

        #expect(reply.text == "Oat milk today, the passport tomorrow at 09:00 and the cleaner on Monday.")
        // One read, across every list, of incomplete Reminders up to the end of the 9th.
        #expect(fake.queries.count == 1)
        #expect(fake.queries.first?.lists == nil)
        #expect(fake.queries.first?.completion == .incomplete)
        #expect(fake.queries.first?.dueEnd == Self.date("2026-12-09T23:59:59Z"))

        // Source order: message -> toolCall -> one item per Reminder, by due time -> reply.
        let entries = try harness.source.newest(20)
        #expect(entries.map(\.kind) == [.message, .toolCall, .item, .item, .item, .reply])

        let toolCall = entries[1]
        let items = Array(entries[2...4])
        #expect(toolCall.target == message.id)
        #expect(toolCall.toolCall?.toolName == "reminders_list")
        #expect(items.allSatisfy { $0.target == toolCall.id })
        #expect(items.allSatisfy { $0.item?.service == .reminders && $0.item?.kind == .reminder })
        // The service reference is the external identifier, never the local one.
        #expect(items.map { $0.item?.serviceID } == ["ext-milk", "ext-passport", "ext-cleaner"])
        #expect(items.map { $0.item?.title } == ["Buy oat milk", "Renew the passport", "Pay the cleaner"])
        #expect(items[0].item?.details.contains(ItemDetail(label: "List", value: "Shopping")) == true)
        #expect(items[0].item?.details.contains(ItemDetail(label: "Due", value: "2026-12-03")) == true)
        #expect(items[1].item?.details.contains(ItemDetail(label: "Due", value: "2026-12-04T09:00:00Z")) == true)
        #expect(
            items[2].item?.details.contains(ItemDetail(label: "Repeats", value: "Every month on the first Mon"))
                == true)

        // ChatTimeline folds the Reminder Items onto their tool call above the reply.
        let timeline = ChatTimeline(entries)
        #expect(timeline.entries.map(\.id) == [message.id, toolCall.id, reply.id])
        #expect(timeline.items(for: toolCall.id).map(\.id) == items.map(\.id))

        // Reminder text is stored and searchable.
        let hits = try harness.source.search("\"top drawer\"", limit: 5)
        #expect(hits.contains { $0.id == items[1].id })

        // The read is one Call for Reminders, at no quota cost, holding no content.
        let connectorCalls = try activity.calls(forTurn: message.id).filter { $0.kind.connectorService != nil }
        #expect(connectorCalls.map(\.kind) == [.connector(service: "reminders", operation: "reminders_list")])
        #expect(connectorCalls.map(\.quotaCost) == [0])
        #expect(connectorCalls.map(\.outcome) == [.succeeded])
        #expect(connectorCalls.first?.kind.displayTitle.hasPrefix("Reminders") == true)
        let encoded = String(decoding: try JSONEncoder().encode(connectorCalls), as: UTF8.self)
        #expect(!encoded.contains("passport"))
    }

    @Test func namingAListReadsOnlyThatList() async throws {
        let fake = Self.fake()
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("reminders_list", ["list": "shopping", "status": "", "due_start": "", "due_end": ""]),
            .text("Just oat milk.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: RemindersTools.tools(client: fake, timeZone: Self.utc))

        _ = try await harness.engine.send("What's on my Shopping list?")
        _ = try await harness.settledReply(number: 1)

        #expect(fake.queries.map(\.lists) == [["shopping"]])
        let entries = try harness.source.newest(20)
        #expect(entries.map(\.kind) == [.message, .toolCall, .item, .reply])
        #expect(entries[2].item?.serviceID == "ext-milk")
    }

    @Test func aChangedReminderIsANewVersionOfTheSameItem() async throws {
        let fake = Self.fake()
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            // Read by the local identifier: the Item still keys on the external one.
            .toolCall("reminders_get", ["reminder_id": "local-passport"]),
            .text("Friday at 09:00."),
            .toolCall("reminders_get", ["reminder_id": "ext-passport"]),
            .text("Moved to Monday.")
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

        #expect(fake.calls == [.reminder(identifier: "local-passport"), .reminder(identifier: "ext-passport")])
        let items = try harness.source.newest(20).filter { $0.kind == .item }
        #expect(items.count == 2)
        #expect(items.map { $0.item?.serviceID } == ["ext-passport", "ext-passport"])
        #expect(items[0].item?.versionID != items[1].item?.versionID)
        let versions = try harness.source.itemContents(service: .reminders, serviceID: "ext-passport")
        #expect(versions.count == 2)
        #expect(versions.contains { $0.text.contains("Last modified: 2026-12-03T12:00:00Z") })
    }

    @Test func aFailedReadIsAFailedCallAndStoresNoItems() async throws {
        let fake = Self.fake()
        fake.failAll(with: .accessDenied)
        let activity = try ActivityStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("reminders_list", ["list": "", "status": "", "due_start": "", "due_end": ""]),
            .text("I can't reach Reminders: allow full access in System Settings.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini],
            tools: RemindersTools.tools(client: fake, timeZone: Self.utc),
            activity: activity
        )

        let message = try await harness.engine.send("What's due?")
        _ = try await harness.settledReply(number: 1)

        let entries = try harness.source.newest(20)
        #expect(entries.map(\.kind) == [.message, .reply])
        let connectorCalls = try activity.calls(forTurn: message.id).filter { $0.kind.connectorService != nil }
        #expect(connectorCalls.map(\.kind) == [.connector(service: "reminders", operation: "reminders_list")])
        #expect(connectorCalls.first?.outcome.isFailure == true)
    }
}
