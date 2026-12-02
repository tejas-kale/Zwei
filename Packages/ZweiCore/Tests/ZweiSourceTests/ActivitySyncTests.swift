import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiSource

@Suite struct ActivitySyncTests {
    @Test func activityRecordStoresCallDetailsInEncryptedFieldsOnly() throws {
        let turnID = EntryID()
        let call = ActivityCall(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            device: DeviceID("mac"),
            kind: .connector(service: "gmail", operation: "gmail_search"),
            source: .workflow(id: "wf-1", name: "Morning brief"),
            reference: .turn(turnID),
            quotaCost: 3,
            estimatedCostUSD: 0,
            latencyMs: 210,
            outcome: .failed(reason: "429")
        )

        let record = try ActivitySyncSchema.record(for: call)
        #expect(record.id.zoneName == ActivitySyncSchema.zoneName)
        #expect(record.id.type == ActivitySyncSchema.callRecordType)
        #expect(record.id.name == call.id.uuidString)

        // Plain fields hold only envelope metadata (kind, writtenAt, device), never Call details.
        #expect(record[plain: .kind] == .string(ActivitySyncSchema.callRecordType))
        #expect(record[plain: .device] == .string("mac"))
        #expect(record[plain: .target] == nil)

        // Encrypted payload holds the full Call and round-trips cleanly.
        #expect(record[encrypted: .payload]?.data != nil)
        let decoded = try ActivitySyncSchema.call(from: record)
        #expect(decoded == call)
    }

    @Test func legacyCloudCallIsCountedOnceAndRetainedWithoutSequence() async throws {
        let server = FakeSyncServer()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let call = ActivityCall(startedAt: now.addingTimeInterval(-100 * 86_400),
            device: DeviceID("phone"), kind: .gemini(brain: .neon), source: .chat,
            estimatedCostUSD: 1, latencyMs: 1, outcome: .succeeded)
        await server.seed(zone: ActivitySyncSchema.zoneName, records: [try ActivitySyncSchema.record(for: call)])
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), clock: { now })
        let sync = ActivitySync(activity: store, engineFactory: server.engineFactory())
        try await sync.start()
        try await sync.fetchChanges()
        try await sync.sendChanges()
        #expect(try store.call(call.id) == nil)
        #expect(try store.monthlyTotals().first?.estimatedCostUSD == 1)
        #expect(await server.records(inZone: ActivitySyncSchema.zoneName).contains { $0.id.type == ActivitySyncSchema.callRecordType })
        let lateStore = try ActivityStore.open(at: nil, device: DeviceID("late"), clock: { now })
        let lateSync = ActivitySync(activity: lateStore, engineFactory: server.engineFactory())
        try await lateSync.start()
        try await lateSync.fetchChanges()
        #expect(try lateStore.call(call.id) == nil)
        #expect(try lateStore.monthlyTotals().first?.estimatedCostUSD == 1)
        try await lateSync.fetchChanges()
        #expect(try lateStore.monthlyTotals().first?.callCount == 1)
        await lateSync.stop()
        await sync.stop()
    }

    @Test func expiredCallsKeepOneMonthlyCloudTotalRatherThanPerCallDetails() async throws {
        let server = FakeSyncServer()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-100 * 86_400)
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), clock: { now })
        let sync = ActivitySync(activity: store, engineFactory: server.engineFactory())
        for cost in [1.0, 2.0] {
            try store.record(ActivityCall(startedAt: old, device: DeviceID("mac"), kind: .gemini(brain: .neon),
                                          source: .chat, estimatedCostUSD: cost, latencyMs: 1, outcome: .succeeded))
        }
        try await sync.start()
        try await sync.syncNow()
        let cloud = await server.records(inZone: ActivitySyncSchema.zoneName)
        #expect(cloud.filter { $0.id.type == ActivitySyncSchema.contributionRecordType }.count == 1)
        let late = try ActivityStore.open(at: nil, device: DeviceID("late"), clock: { now })
        let lateSync = ActivitySync(activity: late, engineFactory: server.engineFactory())
        try await lateSync.start()
        try await lateSync.fetchChanges()
        #expect(try late.monthlyTotals().first?.estimatedCostUSD == 3)
        await lateSync.stop()
        await sync.stop()
    }

    @Test func uploadedCallExpiresOnlyAfterItsMonthlySnapshotIsSaved() async throws {
        let server = FakeSyncServer()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Mutex(now)
        let store = try ActivityStore.open(at: nil, device: DeviceID("mac"), clock: { clock.withLock { $0 } })
        let sync = ActivitySync(activity: store, engineFactory: server.engineFactory())
        try await sync.start()
        let call = ActivityCall(startedAt: now, device: DeviceID("mac"), kind: .gemini(brain: .neon),
                                source: .chat, estimatedCostUSD: 1, outcome: .succeeded)
        try store.record(call)
        try await sync.sendChanges()
        #expect(await server.records(inZone: ActivitySyncSchema.zoneName).contains { $0.id == ActivitySyncSchema.recordID(for: call.id) })
        clock.withLock { $0 = now.addingTimeInterval(100 * 86_400) }
        try await sync.sendChanges()
        #expect(await server.records(inZone: ActivitySyncSchema.zoneName).allSatisfy { $0.id != ActivitySyncSchema.recordID(for: call.id) })
        let phone = try ActivityStore.open(at: nil, device: DeviceID("phone"), clock: { clock.withLock { $0 } })
        let phoneSync = ActivitySync(activity: phone, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await phoneSync.fetchChanges()
        #expect(try phone.monthlyTotals().first?.estimatedCostUSD == 1)
        #expect(try phone.call(call.id) == nil)
        await phoneSync.stop()
        await sync.stop()
    }

    @Test func lateDeviceIgnoresOutOfOrderMonthlySnapshots() async throws {
        let server = FakeSyncServer()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = try ActivityStore.open(at: nil, device: DeviceID("mac"), clock: { now })
        let writerSync = ActivitySync(activity: writer, engineFactory: server.engineFactory())
        try await writerSync.start()
        try writer.record(ActivityCall(startedAt: now, device: DeviceID("mac"), kind: .gemini(brain: .neon),
                                       source: .chat, estimatedCostUSD: 1, outcome: .succeeded))
        try await writerSync.sendChanges()
        let first = try #require(await server.records(inZone: ActivitySyncSchema.zoneName).first { $0.id.type == ActivitySyncSchema.contributionRecordType })
        try writer.record(ActivityCall(startedAt: now, device: DeviceID("mac"), kind: .gemini(brain: .neon),
                                       source: .chat, estimatedCostUSD: 2, outcome: .succeeded))
        try await writerSync.sendChanges()
        let newest = try #require(await server.records(inZone: ActivitySyncSchema.zoneName).first { $0.id.type == ActivitySyncSchema.contributionRecordType })
        #expect(first.id != newest.id)
        let replay = FakeSyncServer()
        await replay.seed(zone: ActivitySyncSchema.zoneName, records: [newest, first])
        let reader = try ActivityStore.open(at: nil, device: DeviceID("phone"), clock: { now })
        let readerSync = ActivitySync(activity: reader, engineFactory: replay.engineFactory())
        try await readerSync.start()
        try await readerSync.fetchChanges()
        #expect(try reader.monthlyTotals().first?.estimatedCostUSD == 3)
        await replay.seed(zone: ActivitySyncSchema.zoneName, records: [first])
        try await readerSync.fetchChanges()
        #expect(try reader.monthlyTotals().first?.estimatedCostUSD == 3)
        await readerSync.stop()
        await writerSync.stop()
    }

    @Test func callsSyncBetweenTwoDevicesInBothDirectionsThroughCKSyncEngine() async throws {
        let server = FakeSyncServer()
        let now = Date(timeIntervalSince1970: 1_764_676_800)
        let macStore = try ActivityStore.open(at: nil, device: DeviceID("mac"), clock: { now })
        let phoneStore = try ActivityStore.open(at: nil, device: DeviceID("iphone"), clock: { now })

        let macSync = ActivitySync(activity: macStore, engineFactory: server.engineFactory())
        let phoneSync = ActivitySync(activity: phoneStore, engineFactory: server.engineFactory())
        try await macSync.start()
        try await phoneSync.start()

        let macCall = ActivityCall(
            startedAt: now, device: DeviceID("mac"), kind: .gemini(brain: .hydrogen), source: .chat,
            inputTokens: 100_000, outputTokens: 20_000, estimatedCostUSD: 0.11, latencyMs: 500, outcome: .succeeded)
        let phoneCall = ActivityCall(
            startedAt: now.addingTimeInterval(30), device: DeviceID("iphone"), kind: .gemini(brain: .lite),
            source: .chat, inputTokens: 50_000, outputTokens: 10_000, estimatedCostUSD: 0.009, latencyMs: 220,
            outcome: .succeeded)

        try macStore.record(macCall)
        try phoneStore.record(phoneCall)

        try await macSync.syncNow()
        try await phoneSync.syncNow()
        try await macSync.fetchChanges()

        // Both devices now have both Calls and matching monthly totals (without double-counting).
        #expect(try macStore.call(phoneCall.id) == phoneCall)
        #expect(try phoneStore.call(macCall.id) == macCall)

        let month = YearMonth.from(now)
        let macSummary = try macStore.spendSummary(for: month, budgetUSD: 50)
        let phoneSummary = try phoneStore.spendSummary(for: month, budgetUSD: 50)
        #expect(abs(macSummary.totalEstimatedUSD - 0.119) < 0.0001)
        #expect(abs(phoneSummary.totalEstimatedUSD - 0.119) < 0.0001)

        // All records on the server are in the Activity zone with encrypted payload.
        let cloudRecords = await server.records(inZone: ActivitySyncSchema.zoneName)
        #expect(cloudRecords.filter { $0.id.type == ActivitySyncSchema.callRecordType }.count == 2)
        #expect(cloudRecords.allSatisfy { $0[encrypted: .payload]?.data != nil })

        // Sync engine state was persisted in ActivityStore's local values.
        #expect(try macStore.localValue(for: ActivitySync.engineStateKey) != nil)
        #expect(try phoneStore.localValue(for: ActivitySync.engineStateKey) != nil)

        await macSync.stop()
        await phoneSync.stop()
    }
}
