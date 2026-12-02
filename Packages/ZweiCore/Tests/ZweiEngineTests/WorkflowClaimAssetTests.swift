import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// The public CloudKit protocol rejects oversized inline records, just as CKRecord does; assets do not count.
private struct SizedClaimCloud: MemoryCloudDatabase {
    let cloud = InMemoryMemoryCloudDatabase()
    func fetch(recordType: String, id: String) async throws -> MemoryCloudRecord? { try await cloud.fetch(recordType: recordType, id: id) }
    func fetchAll(recordType: String) async throws -> [MemoryCloudRecord] { try await cloud.fetchAll(recordType: recordType) }
    func delete(recordType: String, id: String) async throws { try await cloud.delete(recordType: recordType, id: id) }
    func saveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord {
        let bytes = (Array(record.plain.values) + Array(record.encrypted.values)).reduce(0) { total, value in
            switch value {
            case .data(let data): total + data.count
            case .string(let text): total + text.utf8.count
            case .int, .date: total + 8
            case .asset: total
            }
        }
        guard bytes <= 1_048_576 else { throw MemoryCloudError.other("Record exceeds the 1 MiB inline limit") }
        return try await cloud.saveIfUnchanged(record)
    }
}

@Suite struct WorkflowClaimAssetTests {
    @Test func largePendingBatchSurvivesCASAndRetryOnAnotherDevice() async throws {
        let cloud = SizedClaimCloud()
        let mac = WorkflowClaimManager(cloud: cloud)
        let phone = WorkflowClaimManager(cloud: cloud)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .claimed(let claim) = try await mac.tryClaim(workflowID: "watch", due: now, by: DeviceID("mac"), now: now) else {
            Issue.record("Could not acquire claim"); return
        }
        let items = (0..<5).map { ItemDraft(service: .gmail, kind: .email, serviceID: "email-\($0)", title: "Email",
                                           fullText: String(repeating: "Private body ", count: 20_000)) }
        let pending = WatchPending(spec: WatchSpec(service: "gmail", sentence: "Email", filter: "from:anna"), cursor: "history-2", items: items)
        let staged = try await mac.stageWatch(claim, pending: pending)
        #expect(staged.watchState?.cursor == nil)
        #expect(staged.watchPending == pending)
        // A stale CAS must still fail; putting the batch in an asset must not weaken ownership.
        await #expect(throws: MemoryCloudError.self) { _ = try await mac.renew(claim, now: now) }
        _ = try await mac.fail(staged, now: now, policy: WorkflowRetryPolicy(delays: [60]))
        let later = now.addingTimeInterval(61)
        guard case .claimed(let retry) = try await phone.tryClaim(workflowID: "watch", due: later, by: DeviceID("phone"), now: later, preserveUnfinished: true) else {
            Issue.record("Could not retry the pending batch"); return
        }
        #expect(retry.watchPending == pending)
        #expect(retry.attempts == 2)
        #expect(retry.watchState?.cursor == nil)
        // A long-lived Watch can have more handled IDs than fit inline even after its pending batch is cleared.
        let progress = WatchState(cursor: "history-2", handled: (0..<18_000).map {
            WatchHandled(key: "gmail:email-\($0)", version: String(repeating: "v", count: 64))
        }, service: "gmail", filter: "from:anna")
        try await phone.finish(retry, now: later, watchState: progress)
        let fetched = try #require(try await mac.fetch(workflowID: "watch"))
        #expect(fetched.watchPending == nil)
        #expect(fetched.watchState == progress)
    }
}
