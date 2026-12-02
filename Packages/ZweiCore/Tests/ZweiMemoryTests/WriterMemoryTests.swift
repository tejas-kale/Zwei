import Foundation
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

@Suite struct WriterMemoryTests {
    let mac = DeviceID("test-mac")
    let iphone = DeviceID("test-iphone")

    // MARK: Encrypted CloudKit records & conflict merge

    @Test func topicNotesAndCoreStoreContentOnlyInEncryptedFields() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let store = MemoryNoteStore(cloud: cloud)
        let entryID = EntryID()

        let core = TopicNote(
            id: TopicNote.coreID,
            title: TopicNote.coreTitle,
            body: "Lives in Berlin [\(entryID)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            isCore: true
        )
        let flat = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "Boiler rattled on 2026-11-15 [\(entryID)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )

        try await store.save(core)
        try await store.save(flat)

        let coreRecord = try #require(cloud.storedRecord(recordType: MemoryCloudSchema.noteRecordType, id: "core"))
        let flatRecord = try #require(
            cloud.storedRecord(recordType: MemoryCloudSchema.noteRecordType, id: "berlin-flat"))

        // Content is strictly in encrypted fields, never plain.
        #expect(coreRecord.encrypted["body"]?.string == core.body)
        #expect(coreRecord.encrypted["title"]?.string == "Core")
        #expect(coreRecord.plain["body"] == nil)
        #expect(coreRecord.plain["title"] == nil)

        #expect(flatRecord.encrypted["body"]?.string == flat.body)
        #expect(flatRecord.encrypted["title"]?.string == "Berlin flat")
        #expect(flatRecord.plain["body"] == nil)
        #expect(flatRecord.plain["title"] == nil)

        // Another device refreshes from CloudKit and reads identical notes.
        let otherStore = MemoryNoteStore(cloud: cloud)
        try await otherStore.refresh()
        #expect(try otherStore.core()?.body == core.body)
        #expect(try otherStore.note(named: "Berlin flat")?.body == flat.body)
    }

    @Test func conflictOnSaveMergesWithServerHandEditInsteadOfOverwriting() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let deviceA = MemoryNoteStore(cloud: cloud)
        let deviceB = MemoryNoteStore(cloud: cloud)
        let e1 = EntryID()
        let e2 = EntryID()
        let e3 = EntryID()

        let initial = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Signed lease in 2025 [\(e1)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try await deviceA.save(initial)
        try await deviceB.refresh()

        // Device A saves a hand edit first (advancing the server changeTag).
        let handEdit = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Signed lease in 2025 [\(e1)].\n- Landlord phone is +49 30 5550199 [\(e2)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        try await deviceA.save(handEdit)

        // Device B's Writer still holds the old changeTag and saves its own revision.
        let writerRevision = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Signed lease in 2025 [\(e1)].\n- Boiler pressure dropped [\(e3)].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
        let merged = try await deviceB.save(writerRevision)

        // Both the hand edit and the Writer's new line survive.
        #expect(merged.body.contains("Landlord phone is +49 30 5550199"))
        #expect(merged.body.contains("Boiler pressure dropped"))
    }

    @Test func coreEnforces2000CharacterLimit() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let store = MemoryNoteStore(cloud: cloud)

        let exact = String(repeating: "a", count: TopicNote.coreCharacterLimit)
        try await store.save(TopicNote(id: TopicNote.coreID, title: TopicNote.coreTitle, body: exact, updatedAt: Date(), isCore: true))
        #expect(try store.core()?.body.count == 2_000)

        let tooLong = String(repeating: "b", count: TopicNote.coreCharacterLimit + 1)
        await #expect(throws: MemoryStoreError.coreExceedsLimit(count: 2_001, limit: 2_000)) {
            try await store.save(
                TopicNote(id: TopicNote.coreID, title: TopicNote.coreTitle, body: tooLong, updatedAt: Date(), isCore: true))
        }

        // Writer tool also rejects over-limit Core cleanly with guidance.
        let tools = WriterTools.make(notes: store)
        let writeCore = try #require(tools.first { $0.name == "write_core" })
        let output = try await writeCore.execute(["body": tooLong], ToolContext(turn: EntryID())).text
        #expect(output.contains("2001"))
        #expect(output.contains("2000"))
    }

    @Test func writerToolsDropLinesCitingRedactedEntriesAtSave() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let store = MemoryNoteStore(cloud: cloud)
        let keptID = EntryID()
        let redactedID = EntryID()

        let tools = WriterTools.make(notes: store, redactedEntryIDs: { [redactedID] })
        let writeNote = try #require(tools.first { $0.name == "write_topic_note" })

        _ = try await writeNote.execute(
            [
                "title": "Health",
                "body": "- Runs 10k every Sunday [\(keptID)].\n- Secret medication note [\(redactedID)].",
            ],
            ToolContext(turn: EntryID())
        )

        let saved = try #require(try store.note(named: "Health"))
        #expect(saved.body.contains("Runs 10k every Sunday"))
        #expect(!saved.body.contains("Secret medication note"))
    }

    // MARK: Lease & cursor

    @Test func leaseAcquireRenewCommitAndExpiryTakeover() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let leases = WriterLeaseManager(cloud: cloud)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Mac acquires 5-minute lease.
        let lease1 = try #require(try await leases.tryAcquire(holder: mac, now: t0))
        #expect(lease1.holder == mac)
        #expect(lease1.expiresAt == t0.addingTimeInterval(5 * 60))
        #expect(lease1.cursor == nil)

        // iPhone cannot steal the lease while unexpired.
        let blocked = try await leases.tryAcquire(holder: iphone, now: t0.addingTimeInterval(60))
        #expect(blocked == nil)

        // Mac renews after 1 minute; expiry extends by 5 minutes, cursor unchanged.
        let t1 = t0.addingTimeInterval(60)
        let renewed = try await leases.renew(lease1, now: t1)
        #expect(renewed.expiresAt == t1.addingTimeInterval(5 * 60))
        #expect(renewed.cursor == nil)

        // Suppose Mac dies without committing: once the renewed lease expires, iPhone takes over with cursor intact.
        let afterExpiry = renewed.expiresAt.addingTimeInterval(1)
        let takenOver = try #require(try await leases.tryAcquire(holder: iphone, now: afterExpiry))
        #expect(takenOver.holder == iphone)
        #expect(takenOver.cursor == nil)

        // iPhone finishes and commits cursor.
        let cursor1 = EntryID()
        let committed = try await leases.commitAndRelease(takenOver, cursor: cursor1, now: afterExpiry.addingTimeInterval(10))
        #expect(committed.cursor == cursor1)

        // Next acquisition by Mac sees cursor1.
        let lease2 = try #require(try await leases.tryAcquire(holder: mac, now: afterExpiry.addingTimeInterval(11)))
        #expect(lease2.cursor == cursor1)

        // On failure, releaseWithoutAdvancingCursor keeps cursor1.
        try await leases.releaseWithoutAdvancingCursor(lease2, now: afterExpiry.addingTimeInterval(15))
        let afterFailure = try #require(try await leases.fetch())
        #expect(afterFailure.cursor == cursor1)
    }

    // MARK: Trigger policy & failure status

    @Test func triggerPolicyFiresOnQuietPeriodOrEntryThresholdWhicheverComesFirst() {
        let policy = WriterTriggerPolicy(quietInterval: 10 * 60, entryThreshold: 20)
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        // Empty -> nil.
        #expect(policy.evaluate(unprocessedEntries: [], now: base.addingTimeInterval(999)) == nil)

        // 5 entries, only 9 minutes quiet -> not yet.
        let five = (0..<5).map { i in
            SourceEntry(kind: .message, writtenAt: base.addingTimeInterval(Double(i)), device: mac, text: "m\(i)")
        }
        #expect(policy.evaluate(unprocessedEntries: five, now: base.addingTimeInterval(4 + 9 * 60)) == nil)

        // 5 entries, 10 minutes quiet -> triggers quietPeriod.
        let quietTrigger = policy.evaluate(unprocessedEntries: five, now: base.addingTimeInterval(4 + 10 * 60))
        if case .quietPeriod = quietTrigger {} else {
            Issue.record("Expected quietPeriod trigger, got \(String(describing: quietTrigger))")
        }

        // 20 entries, 0 seconds quiet -> triggers entryThreshold immediately.
        let twenty = (0..<20).map { i in
            SourceEntry(kind: .message, writtenAt: base.addingTimeInterval(Double(i)), device: mac, text: "m\(i)")
        }
        #expect(policy.evaluate(unprocessedEntries: twenty, now: base.addingTimeInterval(19)) == .entryThreshold(count: 20))

        // .memoryUpdated entries alone never trigger.
        let onlyUpdate = [SourceEntry(kind: .memoryUpdated, writtenAt: base, device: mac, text: "Recent")]
        #expect(policy.evaluate(unprocessedEntries: onlyUpdate, now: base.addingTimeInterval(3600)) == nil)
    }

    @Test func writerStatusShowsFailingReasonOnlyAfterThreeConsecutiveFailures() throws {
        let source = try SourceStore.open(at: nil, device: mac)
        var status = WriterStatus()
        let updatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        status.recordSuccess(at: updatedAt)

        // 1 and 2 failures stay quiet.
        status.recordFailure(reason: "429 rate limit")
        #expect(!status.isFailing)
        #expect(!status.formatted(dateFormatter: { _ in "12:00" }).contains("failing:"))

        status.recordFailure(reason: "429 rate limit")
        #expect(!status.isFailing)
        #expect(!status.formatted(dateFormatter: { _ in "12:00" }).contains("failing:"))

        // 3rd failure in a row surfaces the exact required status format.
        status.recordFailure(reason: "quota exceeded")
        #expect(status.isFailing)
        #expect(status.formatted(dateFormatter: { _ in "12:00" }) == "Memory last updated 12:00, failing: quota exceeded")

        // Persists across reload in SourceStore.
        status.save(to: source)
        let reloaded = WriterStatus.load(from: source)
        #expect(reloaded == status)

        // Next success resets consecutiveFailures.
        status.recordSuccess(at: updatedAt.addingTimeInterval(600))
        #expect(!status.isFailing)
        #expect(status.formatted(dateFormatter: { _ in "12:10" }) == "Memory last updated 12:10")
    }

    // MARK: Derived views (Links and Timeline rebuilt by code)

    @Test func linksAndTimelineAreRebuiltByCodeFromNotes() throws {
        let source = try SourceStore.open(at: nil, device: mac)
        let e1 = try source.append(.message("Moving to Berlin"))
        let e2 = try source.append(.message("Half-marathon registered"))

        let flat = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "# Berlin flat\n- Lease started 2025-11-01 [\(e1.id)].\n- See [[Running]] for local parks.",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let running = TopicNote(
            id: "running",
            title: "Running",
            body: "# Running\n- Berlin half-marathon on 15 March 2026 [\(e2.id)].\n- Training near [[Berlin flat]].",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
        let notes = InMemoryNoteStore(notes: [flat, running])

        let derived = try MemoryDerivedViews.rebuild(from: source, notes: notes)

        // Links rebuilt by code.
        let flatLinks = try #require(derived.links.links(forNote: "Berlin flat"))
        #expect(flatLinks.outgoing == ["Running"])
        #expect(flatLinks.incoming == ["Running"])
        #expect(flatLinks.citedEntries == [e1.id])

        // Timeline rebuilt by code in chronological date order.
        #expect(derived.timeline.events.count == 2)
        #expect(derived.timeline.events[0].dateText == "2025-11-01")
        #expect(derived.timeline.events[0].noteTitle == "Berlin flat")
        #expect(derived.timeline.events[0].citedEntries == [e1.id])
        #expect(derived.timeline.events[1].dateText == "15 March 2026")
        #expect(derived.timeline.events[1].noteTitle == "Running")
        #expect(derived.timeline.events[1].citedEntries == [e2.id])
    }
}
