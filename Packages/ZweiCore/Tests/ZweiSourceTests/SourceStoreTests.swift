import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiSource

/// A clock tests can set.
final class TestClock: Sendable {
    private let now: Mutex<Date>
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { now = Mutex(start) }
    var date: Date { now.withLock { $0 } }
    func set(_ date: Date) { now.withLock { $0 = date } }
    func advance(_ seconds: TimeInterval) { now.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

@Suite struct SourceStoreTests {
    let iPhone = DeviceID("iphone")
    let mac = DeviceID("mac")

    func store(device: DeviceID = DeviceID("iphone"), clock: TestClock = TestClock(), at url: URL? = nil) throws
        -> SourceStore
    {
        try SourceStore.open(at: url, device: device, clock: { clock.date })
    }

    @Test func anAppendedEntryCarriesItsEnvelope() throws {
        let clock = TestClock()
        let source = try store(clock: clock)

        let message = try source.append(.message("Hello"))
        let reply = try source.append(NewEntry(kind: .reply, target: message.id, text: "Hi", status: .complete))

        #expect(message.kind == .message)
        #expect(message.device == iPhone)
        #expect(message.target == nil)
        #expect(message.writtenAt == clock.date)
        #expect(reply.target == message.id)
        #expect(try source.entry(message.id) == message)
        #expect(try source.entry(reply.id) == reply)
    }

    @Test func timeWrittenNeverPrecedesTheNewestEntrySeen() throws {
        let clock = TestClock()
        let source = try store(clock: clock)
        let first = try source.append(.message("One"))

        // The clock goes back (a manual change, or NTP), and an entry from another device is ahead of this one.
        clock.advance(-60)
        let second = try source.append(.message("Two"))
        let ahead = SourceEntry(
            kind: .message, writtenAt: first.writtenAt.addingTimeInterval(30), device: mac, text: "From the Mac")
        try source.insert(ahead)
        let third = try source.append(.message("Three"))

        #expect(second.writtenAt > first.writtenAt)
        #expect(third.writtenAt > ahead.writtenAt)
        #expect(try source.newest(10).map(\.text) == ["One", "Two", "From the Mac", "Three"])
    }

    @Test func orderIsTimeWrittenThenDevice() throws {
        let clock = TestClock()
        let source = try store(device: mac, clock: clock)
        let at = clock.date.addingTimeInterval(-10)
        // Inserted out of order, as sync delivers them.
        try source.insert(SourceEntry(kind: .message, writtenAt: at.addingTimeInterval(1), device: iPhone, text: "c"))
        try source.insert(SourceEntry(kind: .message, writtenAt: at, device: DeviceID("zz-ipad"), text: "b"))
        try source.insert(SourceEntry(kind: .message, writtenAt: at, device: DeviceID("aa-ipad"), text: "a"))

        #expect(try source.newest(10).map(\.text) == ["a", "b", "c"])
    }

    @Test func aTurnsReplyFollowsItsMessageEvenWhenTheClockIsBehind() throws {
        let clock = TestClock()
        let source = try store(device: iPhone, clock: clock)
        // The Mac's message, synced in, is a minute ahead of this device's clock.
        let message = SourceEntry(
            kind: .message, writtenAt: clock.date.addingTimeInterval(60), device: mac, text: "Asked on the Mac")
        try source.insert(message)

        let reply = try source.append(NewEntry(kind: .reply, target: message.id, text: "Answered here"))

        #expect(try source.newest(10).map(\.id) == [message.id, reply.id])
    }

    @Test func entriesAreAppendOnly() throws {
        let source = try store()
        let message = try source.append(.message("Original"))
        var changed = message
        changed.text = "Rewritten"

        #expect(try source.insert(changed) == false)
        #expect(try source.entry(message.id)?.text == "Original")
        #expect(try source.newest(10).count == 1)
    }

    @Test func entriesOutliveTheStoreAndTheClockCarriesOn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-source-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Zwei.sqlite")
        let clock = TestClock()

        var source: SourceStore? = try store(clock: clock, at: url)
        let message = try source!.append(.message("Remember me"))
        source?.close()
        source = nil

        clock.advance(-3600)
        let reopened = try store(clock: clock, at: url)
        let later = try reopened.append(.message("Later"))
        #expect(try reopened.newest(10).map(\.text) == ["Remember me", "Later"])
        #expect(later.writtenAt > message.writtenAt)
        reopened.close()
    }

    @Test func pagesGoBackFromTheNewest() throws {
        let clock = TestClock()
        let source = try store(clock: clock)
        for n in 1...7 {
            clock.advance(1)
            _ = try source.append(.message("m\(n)"))
        }

        let newest = try source.newest(3)
        #expect(newest.map(\.text) == ["m5", "m6", "m7"])
        let older = try source.page(before: newest[0].id, limit: 3)
        #expect(older.map(\.text) == ["m2", "m3", "m4"])
        let oldest = try source.page(before: older[0].id, limit: 3)
        #expect(oldest.map(\.text) == ["m1"])
        #expect(try source.entries(after: older[2].id).map(\.text) == ["m5", "m6", "m7"])
    }

    @Test func fullTextSearchFindsEntriesByWords() throws {
        let source = try store()
        _ = try source.append(.message("The boiler is making a noise again"))
        _ = try source.append(.message("Booked the dentist for Tuesday"))
        _ = try source.append(NewEntry(kind: .reply, text: "Call a plumber about the boiler"))

        #expect(Set(try source.search("boiler", limit: 10).map(\.text)) == [
            "The boiler is making a noise again", "Call a plumber about the boiler",
        ])
        #expect(try source.search("dentist", limit: 10).map(\.text) == ["Booked the dentist for Tuesday"])
    }

    @Test func insertingBeforeTheNewestCountsAsAReorder() throws {
        let clock = TestClock()
        let source = try store(clock: clock)
        _ = try source.append(.message("Now"))
        #expect(source.reorderCount == 0)

        try source.insert(SourceEntry(kind: .message, writtenAt: clock.date.addingTimeInterval(-5), device: mac, text: "Late"))
        #expect(source.reorderCount == 1)
        try source.insert(SourceEntry(kind: .message, writtenAt: clock.date.addingTimeInterval(5), device: mac, text: "New"))
        #expect(source.reorderCount == 1)
    }

    @Test func localStateIsKeptPerDevice() throws {
        let source = try store()
        #expect(try source.localValue(for: "engine") == nil)
        try source.setLocalValue(Data("42".utf8), for: "engine")
        #expect(try source.localValue(for: "engine") == Data("42".utf8))
        try source.setLocalValue(nil, for: "engine")
        #expect(try source.localValue(for: "engine") == nil)
    }

    @Test func subscribersSeeEveryNewEntry() async throws {
        let source = try store()
        let changes = source.changes()
        let message = try source.append(.message("Hi"))
        try source.insert(SourceEntry(kind: .message, writtenAt: Date(), device: mac, text: "Synced"))

        var seen: [String] = []
        for await entry in changes {
            seen.append(entry.text)
            if seen.count == 2 { break }
        }
        #expect(seen == [message.text, "Synced"])
    }
}
