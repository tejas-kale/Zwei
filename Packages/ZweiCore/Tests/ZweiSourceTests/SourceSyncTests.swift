import Foundation
import Testing
import ZweiDomain
import ZweiSource

@Suite struct SourceSyncTests {
    let iPhone = DeviceID("iphone")
    let mac = DeviceID("mac")

    func openStore(device: DeviceID, clock: TestClock = TestClock(), at url: URL? = nil) throws -> SourceStore {
        try SourceStore.open(at: url, device: device, clock: { clock.date })
    }

    // MARK: Record encoding and plain/encrypted field split

    @Test func entryRecordUsesUUIDAsRecordNameAndKeepsContentEncrypted() throws {
        let clock = TestClock()
        let messageID = EntryID()
        let replyID = EntryID()
        let reply = SourceEntry(
            id: replyID,
            kind: .reply,
            writtenAt: clock.date,
            device: iPhone,
            target: messageID,
            text: "Sensitive answer about the boiler",
            status: .failed(.providerError("Secret prompt quoted in error")),
            author: Brain.hydrogen.model,
            toolResults: [ToolResultRecord(toolName: "gmail_search", text: "Private email body")],
            citations: [EmailCitation(messageID: "m1", sender: "anna@example.com", subject: "Secret", date: "2026-12-02")]
        )

        let record = try SourceSyncSchema.record(for: reply)

        #expect(record.id == CloudRecordID(zoneName: SourceSyncSchema.zoneName, type: SourceSyncSchema.entryRecordType, name: replyID.description))
        #expect(record.id.zoneName == "Source")
        #expect(record.id.type == "SourceEntry")
        #expect(record.id.name == replyID.rawValue.uuidString)

        // Plain fields hold envelope metadata only — never text, errors, tool results, or citations.
        #expect(record[plain: .kind] == .string("reply"))
        #expect(record[plain: .writtenAt] == .date(reply.writtenAt))
        #expect(record[plain: .device] == .string("iphone"))
        #expect(record[plain: .target] == .string(messageID.rawValue.uuidString))
        #expect(Set(record.plain.keys) == [.kind, .writtenAt, .device, .target])

        // Content lives strictly in encrypted fields.
        #expect(record[encrypted: .text] == .string("Sensitive answer about the boiler"))
        #expect(record[encrypted: .payload] != nil)

        // Round-trip restores every field accurately.
        let decoded = try SourceSyncSchema.entry(from: record)
        #expect(decoded == reply)
    }

    @Test func aPostRecordExposesOnlyItsAlertRoutingAndWorkflowName() throws {
        let post = SourceEntry(kind: .post, writtenAt: Date(), device: mac, text: "Private first line",
                               post: PostPayload(workflowID: "brief", workflowName: "Morning brief"))
        let record = try SourceSyncSchema.record(for: post, phonePushEnabled: true)
        #expect(record[plain: .phonePushEnabled] == .int(1))
        #expect(record[plain: .workflowName] == .string("Morning brief"))
        #expect(record[plain: .alertTitle] == .string("Morning brief posted"))
        #expect(record[encrypted: .text] == .string("Private first line"))
        #expect(try SourceSyncSchema.entry(from: record) == post)
    }

    @Test func aPhonePostWrittenInFrontDoesNotAlertTheMac() throws {
        let post = SourceEntry(kind: .post, writtenAt: Date(), device: iPhone, text: "Visible now", post: PostPayload())
        let record = try SourceSyncSchema.record(for: post, suppressMacAlert: true)
        #expect(record[plain: .suppressMacAlert] == .int(1))
        let synced = try #require(try SourceSyncSchema.entry(from: record))
        #expect(synced.post?.suppressMacAlert == true)
    }

    @Test func aRunProposalUsesTheProposalFallbackText() throws {
        let post = SourceEntry(kind: .post, writtenAt: Date(), device: mac, text: "Private",
                               post: PostPayload(workflowName: "Brief", hasProposal: true))
        let record = try SourceSyncSchema.record(for: post, phonePushEnabled: true)
        #expect(record[plain: .alertTitle] == .string("Brief: Proposal waiting"))
    }

    @Test func aPhoneInFrontRecordsThatTheMacShouldStayQuiet() async throws {
        let server = FakeSyncServer()
        let source = try openStore(device: iPhone)
        let sync = SourceSync(source: source, engineFactory: server.engineFactory(), suppressMacAlert: { _ in true })
        try await sync.start()
        let post = try source.append(NewEntry(kind: .post, text: "Visible now", post: PostPayload()))
        try await sync.syncNow()
        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        let record = try #require(records.first(where: { $0.id.name == post.id.description }))
        #expect(record[plain: .suppressMacAlert] == .int(1))
        await sync.stop()
    }

    @Test func aLocallyWrittenPostKeepsItsPhonePushDecisionInCloudKit() async throws {
        let server = FakeSyncServer()
        let source = try openStore(device: mac)
        let sync = SourceSync(source: source, engineFactory: server.engineFactory(), phonePushEnabled: { _ in true })
        try await sync.start()
        let post = try source.append(NewEntry(kind: .post, text: "Private", post: PostPayload(workflowName: "Brief")))
        try await sync.syncNow()
        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        let record = try #require(records.first(where: { $0.id.name == post.id.description }))
        #expect(record[plain: .phonePushEnabled] == .int(1))
        await sync.stop()
    }

    // MARK: State persistence across restart

    @Test func syncEngineStateIsPersistedAndRestoredAcrossRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-sync-state-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("Zwei.sqlite")

        let server = FakeSyncServer()
        let clock = TestClock()

        // First launch: append an entry, sync, verify state persisted.
        let store1 = try openStore(device: iPhone, clock: clock, at: dbURL)
        let sync1 = SourceSync(source: store1, engineFactory: server.engineFactory())
        try await sync1.start()
        let first = try store1.append(.message("Before restart"))
        try await sync1.syncNow()

        let persistedState = try store1.localValue(for: SourceSync.engineStateKey)
        #expect(persistedState != nil)
        #expect(await server.records(inZone: SourceSyncSchema.zoneName).count == 1)

        await sync1.stop()
        store1.close()

        // Reopen on the same file: append an entry offline before starting sync, then start and sync.
        clock.advance(5)
        let store2 = try openStore(device: iPhone, clock: clock, at: dbURL)
        let second = try store2.append(.message("Written while sync was off"))
        let sync2 = SourceSync(source: store2, engineFactory: server.engineFactory())
        try await sync2.start()
        try await sync2.syncNow()

        let serverRecords = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(Set(serverRecords.map(\.id.name)) == [first.id.description, second.id.description])
        #expect(try store2.localValue(for: SourceSync.engineStateKey) != persistedState)

        await sync2.stop()
        store2.close()
    }

    // MARK: Cross-device sync

    @Test func messagesSyncBetweenTwoDevicesInBothDirections() async throws {
        let server = FakeSyncServer()
        let clock = TestClock()

        let phoneStore = try openStore(device: iPhone, clock: clock)
        let macStore = try openStore(device: mac, clock: clock)
        let phoneSync = SourceSync(source: phoneStore, engineFactory: server.engineFactory())
        let macSync = SourceSync(source: macStore, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await macSync.start()

        let fromPhone = try phoneStore.append(.message("Sent on iPhone"))
        try await phoneSync.syncNow()
        try await macSync.syncNow()

        #expect(try macStore.newest(10) == [fromPhone])

        clock.advance(3)
        let fromMac = try macStore.append(.message("Replied on Mac"))
        try await macSync.syncNow()
        try await phoneSync.syncNow()

        #expect(try phoneStore.newest(10) == [fromPhone, fromMac])
        #expect(try macStore.newest(10) == [fromPhone, fromMac])

        // Check records on the server have encrypted text and UUID record names.
        let serverRecords = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(serverRecords.count == 2)
        for record in serverRecords {
            #expect(record[encrypted: .text] != nil)
            #expect(UUID(uuidString: record.id.name) != nil)
        }

        await phoneSync.stop()
        await macSync.stop()
    }

    // MARK: Late-syncing entries slot into place

    @Test func lateSyncingEntriesSlotIntoPlaceByTimeWrittenAndDevice() async throws {
        let server = FakeSyncServer()
        let phoneClock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let macClock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))

        let phoneStore = try openStore(device: iPhone, clock: phoneClock)
        let macStore = try openStore(device: mac, clock: macClock)
        let phoneSync = SourceSync(source: phoneStore, engineFactory: server.engineFactory())
        let macSync = SourceSync(source: macStore, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await macSync.start()

        // iPhone writes an entry at t=0 while offline (does not sync yet).
        let earlyPhone = try phoneStore.append(.message("Early on iPhone"))

        // Both devices write an entry at the exact same timestamp t=10 (device breaks the tie: "iphone" < "mac").
        phoneClock.set(Date(timeIntervalSince1970: 1_800_000_010))
        macClock.set(Date(timeIntervalSince1970: 1_800_000_010))
        let tiedPhone = try phoneStore.append(.message("Tied on iPhone"))
        let tiedMac = try macStore.append(.message("Tied on Mac"))

        // Mac also writes a later entry at t=20 and syncs first.
        macClock.set(Date(timeIntervalSince1970: 1_800_000_020))
        let lateMac = try macStore.append(.message("Later on Mac"))
        try await macSync.syncNow()

        // Now iPhone comes online and syncs; Mac fetches the late-arriving iPhone entries.
        try await phoneSync.syncNow()
        try await macSync.syncNow()

        let expectedOrder = [earlyPhone, tiedPhone, tiedMac, lateMac]
        #expect(try macStore.newest(10) == expectedOrder)
        #expect(try phoneStore.newest(10) == expectedOrder)
        // Late-arriving entries landed before Mac's newest entry, bumping reorderCount.
        #expect(macStore.reorderCount > 0)

        await phoneSync.stop()
        await macSync.stop()
    }

    // MARK: v1 Chats zone and local files deleted once; old record types unused

    @Test func legacyChatsZoneIsDeletedOnceAndOldRecordTypesStayUnused() async throws {
        let server = FakeSyncServer()
        let v1Chat = CloudRecord(id: CloudRecordID(zoneName: SourceSyncSchema.legacyZoneName, type: "Chat", name: UUID().uuidString))
        let v1Message = CloudRecord(id: CloudRecordID(zoneName: SourceSyncSchema.legacyZoneName, type: "Message", name: UUID().uuidString))
        await server.seed(zone: SourceSyncSchema.legacyZoneName, records: [v1Chat, v1Message])
        #expect(await server.zones().contains(SourceSyncSchema.legacyZoneName))

        let store = try openStore(device: iPhone)
        let sync = SourceSync(source: store, engineFactory: server.engineFactory())
        try await sync.start()
        try await sync.syncNow()

        // v1's Chats zone and all its records are gone; flag is persisted.
        #expect(await server.zones().contains(SourceSyncSchema.legacyZoneName) == false)
        #expect(await server.records(inZone: SourceSyncSchema.legacyZoneName).isEmpty)
        #expect(try store.localValue(for: SourceSync.legacyChatsZoneDeletedKey) != nil)

        // Old record types stay unused: if a stray old record existed in Source, it is ignored on fetch.
        let strayOldRecord = CloudRecord(id: CloudRecordID(zoneName: SourceSyncSchema.zoneName, type: "Message", name: UUID().uuidString))
        await server.seed(zone: SourceSyncSchema.zoneName, records: [strayOldRecord])
        try await sync.fetchChanges()
        #expect(try store.newest(10).isEmpty)

        await sync.stop()

        // Prove deletion runs only once: re-creating the zone does not cause a second delete on restart.
        await server.seed(zone: SourceSyncSchema.legacyZoneName, records: [v1Chat])
        let sync2 = SourceSync(source: store, engineFactory: server.engineFactory())
        try await sync2.start()
        try await sync2.syncNow()
        #expect(await server.zones().contains(SourceSyncSchema.legacyZoneName))
        await sync2.stop()
    }

    @Test func missingLegacyChatsZoneStillMarksCleanupDoneOnce() async throws {
        let server = FakeSyncServer()
        let store = try openStore(device: iPhone)
        let sync = SourceSync(source: store, engineFactory: server.engineFactory())
        try await sync.start()
        try await sync.syncNow()

        #expect(try store.localValue(for: SourceSync.legacyChatsZoneDeletedKey) != nil)
        await sync.stop()
    }

    @Test func legacyLocalFilesAreDeletedOnceLeavingZweiSQLiteIntact() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-legacy-files-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let store = try openStore(device: iPhone, at: dir.appendingPathComponent("Zwei.sqlite"))
        defer { store.close() }

        let chatsDir = dir.appendingPathComponent("Chats", isDirectory: true)
        try FileManager.default.createDirectory(at: chatsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: chatsDir.appendingPathComponent("old-chat.json"))
        for file in [
            "working-state.sqlite",
            "working-state.sqlite-wal",
            "working-state.sqlite-shm",
            "audit-log.jsonl",
            "training-examples.jsonl",
            "summary-ratings.jsonl",
        ] {
            try Data("old".utf8).write(to: dir.appendingPathComponent(file))
        }

        let removed = try SourceSync.deleteLegacyLocalFilesOnce(in: dir, store: store)
        #expect(removed.contains("Chats"))
        #expect(removed.contains("working-state.sqlite"))
        #expect(removed.contains("audit-log.jsonl"))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Zwei.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: chatsDir.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("working-state.sqlite").path))
        #expect(try store.localValue(for: SourceSync.legacyLocalFilesDeletedKey) != nil)

        // Running again does nothing (deleted once).
        let sentinel = dir.appendingPathComponent("audit-log.jsonl")
        try Data("new".utf8).write(to: sentinel)
        let secondPass = try SourceSync.deleteLegacyLocalFilesOnce(in: dir, store: store)
        #expect(secondPass.isEmpty)
        #expect(FileManager.default.fileExists(atPath: sentinel.path))
    }

    // MARK: Zone recovery

    @Test func zoneNotFoundRecreatesZoneAndRetriesSave() async throws {
        let server = FakeSyncServer()
        let store = try openStore(device: iPhone)
        // Pretend we already thought the zone existed so we skip initial saveZone.
        try store.setLocalValue(Data([1]), for: SourceSync.sourceZoneCreatedKey)

        let sync = SourceSync(source: store, engineFactory: server.engineFactory())
        try await sync.start()
        let entry = try store.append(.message("Recover my zone"))

        // First send hits zoneNotFound; SourceSync queues saveZone + re-queues the record.
        try await sync.sendChanges()
        // Second send creates the zone and uploads the record.
        try await sync.sendChanges()

        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(records.map(\.id.name) == [entry.id.description])
        await sync.stop()
    }
}
