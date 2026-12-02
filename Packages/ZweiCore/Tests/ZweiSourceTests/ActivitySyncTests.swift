import Foundation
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

    @Test func callsSyncBetweenTwoDevicesInBothDirectionsThroughCKSyncEngine() async throws {
        let server = FakeSyncServer()
        let macStore = try ActivityStore.open(at: nil, device: DeviceID("mac"))
        let phoneStore = try ActivityStore.open(at: nil, device: DeviceID("iphone"))

        let macSync = ActivitySync(activity: macStore, engineFactory: server.engineFactory())
        let phoneSync = ActivitySync(activity: phoneStore, engineFactory: server.engineFactory())
        try await macSync.start()
        try await phoneSync.start()

        let now = Date(timeIntervalSince1970: 1_764_676_800)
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
        #expect(cloudRecords.count == 2)
        #expect(cloudRecords.allSatisfy { $0[encrypted: .payload]?.data != nil })

        // Sync engine state was persisted in ActivityStore's local values.
        #expect(try macStore.localValue(for: ActivitySync.engineStateKey) != nil)
        #expect(try phoneStore.localValue(for: ActivitySync.engineStateKey) != nil)

        await macSync.stop()
        await phoneSync.stop()
    }
}
