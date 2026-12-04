import Foundation
import Testing
import ZweiDomain
import ZweiSource

@Suite struct TimelineSearchAndSyncTests {
    let iPhone = DeviceID("iphone")
    let mac = DeviceID("mac")

    var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return cal
    }

    func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    @Test func windowAroundEntryLoadsSurroundingEntriesAndLateReactions() throws {
        let clock = TestClock(date(2026, 9, 1, 9))
        let store = try SourceStore.open(at: nil, device: iPhone, clock: { clock.date })

        var messages: [SourceEntry] = []
        for i in 1...15 {
            clock.advance(60)
            messages.append(try store.append(.message("Message \(i)")))
        }
        // Add a late reaction targeting Message 8, well after Message 15.
        clock.advance(3600)
        let target = messages[7]
        let lateReaction = try store.append(.reaction("🔥", targeting: target.id))

        let window = try store.window(around: target.id, before: 2, after: 2)

        #expect(window.hasOlder)
        #expect(window.hasNewer)
        #expect(window.entries.contains(target))
        #expect(window.entries.contains(lateReaction))

        let timeline = ChatTimeline(window.entries, calendar: calendar)
        #expect(timeline.entries.map(\.text) == ["Message 6", "Message 7", "Message 8", "Message 9", "Message 10"])
        #expect(timeline.reactionEmojis(for: target.id) == ["🔥"])
    }

    @Test func paletteSearchCombinesFTS5DateBrainAndWorkflowWithAND() throws {
        let store = try SourceStore.open(at: nil, device: iPhone)

        let msgSep10 = SourceEntry(
            kind: .message, writtenAt: date(2026, 9, 10, 9), device: iPhone, text: "Check rent invoice")
        let replyLite = SourceEntry(
            kind: .reply, writtenAt: date(2026, 9, 10, 10), device: iPhone, target: msgSep10.id,
            text: "Rent invoice is paid.", status: .complete, author: Brain.lite.model)
        let replyNeon = SourceEntry(
            kind: .reply, writtenAt: date(2026, 9, 16, 11), device: iPhone, target: msgSep10.id,
            text: "Detailed rent invoice breakdown.", status: .complete, author: Brain.neon.model)
        let postBrief = SourceEntry(
            kind: .post, writtenAt: date(2026, 9, 16, 8), device: mac,
            text: "Morning brief: rent invoice due Friday.", post: PostPayload(workflowID: "Morning brief", workflowName: "Morning brief"))
        let postOther = SourceEntry(
            kind: .post, writtenAt: date(2026, 9, 16, 12), device: mac,
            text: "GitHub triage: 2 PRs open.", post: PostPayload(workflowID: "GitHub triage", workflowName: "GitHub triage"))

        for entry in [msgSep10, replyLite, replyNeon, postBrief, postOther] {
            try store.insert(entry)
        }

        let referenceNow = date(2026, 12, 2, 15)

        // 1. Free words + brain:neon
        let neonRent = PaletteQuery.parse("rent brain:neon", now: referenceNow, calendar: calendar)
        let neonResults = try store.searchPalette(neonRent, calendar: calendar)
        #expect(neonResults.map(\.entry.id) == [replyNeon.id])

        // 2. from:"Workflow name" + free word
        let workflowQuery = PaletteQuery.parse(#"from:"Morning brief" rent"#, now: referenceNow, calendar: calendar)
        let workflowResults = try store.searchPalette(workflowQuery, calendar: calendar)
        #expect(workflowResults.map(\.entry.id) == [postBrief.id])

        // 3. Date with no entries on 14 Sep resolves to nearest day with entries (16 Sep is 2 days away vs 10 Sep 4 days away)
        let nearestDateQuery = PaletteQuery.parse("14 sep", now: referenceNow, calendar: calendar)
        let nearestResults = try store.searchPalette(nearestDateQuery, calendar: calendar)
        #expect(nearestResults.first?.isNearestDayFallback == true)
        #expect(nearestResults.first?.matchedDay == date(2026, 9, 16, 0))
        #expect(nearestResults.map(\.entry.id) == [postBrief.id, replyNeon.id, postOther.id])

        // 4. Exact date (10 Sep) is not marked as fallback
        let exactDateQuery = PaletteQuery.parse("10 sep", now: referenceNow, calendar: calendar)
        let exactResults = try store.searchPalette(exactDateQuery, calendar: calendar)
        #expect(exactResults.first?.isNearestDayFallback == false)
        #expect(exactResults.map(\.entry.id) == [msgSep10.id, replyLite.id])

        // 5. Known workflow names for suggestions
        #expect(try store.knownWorkflowNames() == ["GitHub triage", "Morning brief"])
    }

    @Test func brainPrivateFindsRepliesTheLocalModelWrote() throws {
        let store = try SourceStore.open(at: nil, device: mac)
        let message = SourceEntry(kind: .message, writtenAt: date(2026, 11, 3, 9), device: mac, text: "Plan the trip")
        let privateReply = SourceEntry(
            kind: .reply, writtenAt: date(2026, 11, 3, 10), device: mac, target: message.id,
            text: "Trip plan written on this Mac.", status: .complete, author: Brain.private.model)
        let geminiReply = SourceEntry(
            kind: .reply, writtenAt: date(2026, 11, 4, 10), device: mac, target: message.id,
            text: "Trip plan from Gemini.", status: .complete, author: Brain.hydrogen.model)
        for entry in [message, privateReply, geminiReply] { try store.insert(entry) }

        let query = PaletteQuery.parse("trip brain:private", now: date(2026, 12, 2, 15), calendar: calendar)
        let results = try store.searchPalette(query, calendar: calendar)

        #expect(query.brain == .private)
        #expect(results.map(\.entry.id) == [privateReply.id])
    }

    @Test func reactionsSyncBetweenTwoDevicesAndFoldOntoTheirTarget() async throws {
        let server = FakeSyncServer()
        let clock = TestClock()

        let phoneStore = try SourceStore.open(at: nil, device: iPhone, clock: { clock.date })
        let macStore = try SourceStore.open(at: nil, device: mac, clock: { clock.date })
        let phoneSync = SourceSync(source: phoneStore, engineFactory: server.engineFactory())
        let macSync = SourceSync(source: macStore, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await macSync.start()

        // iPhone writes a Post (e.g. from a Workflow) and syncs to Mac.
        let post = try phoneStore.append(
            NewEntry(kind: .post, text: "Morning brief: all clear", post: PostPayload(workflowID: "Morning brief", workflowName: "Morning brief")))
        try await phoneSync.syncNow()
        try await macSync.syncNow()

        let macBefore = ChatTimeline(try macStore.newest(50), calendar: calendar)
        #expect(macBefore.entries.map(\.id) == [post.id])
        #expect(macBefore.isUnacknowledgedPost(post))

        // Mac reacts with 👍 and syncs back to iPhone.
        clock.advance(5)
        let reaction = try macStore.append(.reaction("👍", targeting: post.id))
        try await macSync.syncNow()
        try await phoneSync.syncNow()

        // Both devices see the reaction folded onto the Post, acknowledging it.
        let phoneTimeline = ChatTimeline(try phoneStore.newest(50), calendar: calendar)
        #expect(phoneTimeline.entries.map(\.id) == [post.id])
        #expect(phoneTimeline.reactions(for: post.id) == [reaction])
        #expect(phoneTimeline.reactionEmojis(for: post.id) == ["👍"])
        #expect(!phoneTimeline.isUnacknowledgedPost(post))

        await phoneSync.stop()
        await macSync.stop()
    }
}
