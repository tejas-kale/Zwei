import Foundation
import CryptoKit
import Synchronization
import ZweiDomain

private struct ActivityCallEnvelope: Codable {
    let sequence: Int
    let month: YearMonth
}

/// CloudKit zone, record type and encrypted-field mapping for Activity Calls.
///
/// Every Call detail (Brain or service and operation, Turn/Run/Watch, tokens/quota, estimated cost, latency, outcome)
/// lives in end-to-end encrypted fields (`CKRecord.encryptedValues`).
public enum ActivitySyncSchema {
    /// The private-database zone holding Activity Calls.
    public static let zoneName = "Activity"
    /// CloudKit record type for one Activity Call.
    public static let callRecordType = "ActivityCall"

    public static let contributionRecordType = "ActivityContribution"

    static func snapshotID(_ snapshot: ActivitySnapshot) -> CloudRecordID {
        let key = "\(snapshot.origin)/\(snapshot.month.key)/\(snapshot.bucket.rawValue)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return CloudRecordID(zoneName: zoneName, type: contributionRecordType,
                             name: "contribution-\(digest)-\(snapshot.sequence)")
    }

    static func snapshotRecord(_ snapshot: ActivitySnapshot) throws -> CloudRecord {
        var record = CloudRecord(id: snapshotID(snapshot))
        record[encrypted: .payload] = .data(try JSONEncoder().encode(snapshot))
        return record
    }

    public static func recordID(for id: UUID) -> CloudRecordID {
        CloudRecordID(zoneName: zoneName, type: callRecordType, name: id.uuidString)
    }

    /// Encodes an ``ActivityCall`` as a ``CloudRecord``, putting minimal envelope metadata in plain fields and the
    /// entire Call payload in end-to-end encrypted fields.
    public static func record(for call: ActivityCall) throws -> CloudRecord {
        try record(for: call, contribution: nil)
    }

    static func record(for call: ActivityCall, contribution: ActivityContribution?) throws -> CloudRecord {
        var record = CloudRecord(id: recordID(for: call.id))
        record[plain: .kind] = .string(callRecordType)
        record[plain: .writtenAt] = .date(call.startedAt)
        record[plain: .device] = .string(call.device.rawValue)
        record[encrypted: .payload] = .data(try JSONEncoder().encode(call))
        if let contribution, let sequence = contribution.sequence {
            record[encrypted: .text] = .data(try JSONEncoder().encode(ActivityCallEnvelope(sequence: sequence, month: contribution.month)))
        }
        return record
    }

    /// Decodes a ``CloudRecord`` into an ``ActivityCall``, or returns `nil` if the record is not an Activity Call.
    public static func call(from record: CloudRecord) throws -> ActivityCall? {
        guard record.id.zoneName == zoneName, record.id.type == callRecordType else { return nil }
        guard let payload = record[encrypted: .payload]?.data else { return nil }
        return try JSONDecoder().decode(ActivityCall.self, from: payload)
    }
}

/// Syncs Activity Calls across devices through a `CKSyncEngine`-shaped driver, persisting engine state in
/// ``ActivityStore``'s per-device local storage and pruning Calls older than 90 days (keeping monthly totals forever).
public actor ActivitySync {
    public static let engineStateKey = "activitySync.ckSyncEngineState"
    public static let zoneCreatedKey = "activitySync.zoneCreated"

    private let activity: ActivityStore
    private let engineFactory: SyncEngineFactory
    private var engine: (any SyncEngineDriver)?
    private var changeWatcher: Task<Void, Never>?
    private var remoteInserted: Set<UUID> = []
    private var enqueuedInSession: Set<UUID> = []

    public init(activity: ActivityStore, engineFactory: @escaping SyncEngineFactory) {
        self.activity = activity
        self.engineFactory = engineFactory
    }

    /// Starts syncing Activity Calls: prunes Calls older than 90 days (leaving monthly totals intact), restores
    /// persisted engine state, creates the `"Activity"` zone if needed, and watches local Call writes.
    public func start() async throws {
        guard engine == nil else { return }

        try activity.pruneCallsOlderThan(days: ActivityStore.retentionDays)

        let savedState = try activity.localValue(for: Self.engineStateKey)
        let bridge = DelegateBridge(owner: self)
        let driver = try engineFactory(savedState, bridge)
        self.engine = driver

        let changes = activity.changes()
        changeWatcher = Task { [weak self] in
            for await call in changes {
                await self?.handleLocalChange(call)
            }
        }

        if (try? activity.localValue(for: Self.zoneCreatedKey)) == nil {
            await driver.add(pendingDatabaseChanges: [.saveZone(ActivitySyncSchema.zoneName)])
        }

        await enqueuePendingLocalCalls()
        await enqueueRetentionChanges()
    }

    public func stop() async {
        changeWatcher?.cancel()
        changeWatcher = nil
        if let engine {
            await engine.stop()
        }
        engine = nil
    }

    public func syncNow() async throws {
        try await sendChanges()
        try await fetchChanges()
    }

    public func sendChanges() async throws {
        guard let engine else { return }
        try activity.pruneCallsOlderThan()
        await enqueuePendingLocalCalls()
        await enqueueRetentionChanges()
        try await engine.sendChanges()
    }

    public func fetchChanges() async throws {
        guard let engine else { return }
        try await engine.fetchChanges()
    }

    // MARK: Local change handling

    private func handleLocalChange(_ call: ActivityCall) async {
        if remoteInserted.remove(call.id) != nil {
            return
        }
        guard call.device == activity.device, !enqueuedInSession.contains(call.id) else { return }
        enqueuedInSession.insert(call.id)
        await engine?.add(pendingRecordZoneChanges: [.saveRecord(ActivitySyncSchema.recordID(for: call.id))])
    }

    private func enqueuePendingLocalCalls() async {
        guard let engine else { return }
        guard let localCalls = try? activity.calls(by: activity.device) else { return }
        var toSave: [PendingRecordZoneChange] = []
        for call in localCalls where !enqueuedInSession.contains(call.id) {
            enqueuedInSession.insert(call.id)
            toSave.append(.saveRecord(ActivitySyncSchema.recordID(for: call.id)))
        }
        if !toSave.isEmpty {
            await engine.add(pendingRecordZoneChanges: toSave)
        }
    }

    private func enqueueRetentionChanges() async {
        guard let engine else { return }
        let snapshots = (try? activity.snapshotsForLocalCalls()) ?? []
        let uploaded = (try? activity.uploadedSnapshotNames()) ?? []
        let deletions = (try? activity.expiredCallIDs()) ?? []
        let obsolete = (try? activity.obsoleteSnapshotNames()) ?? []
        await engine.add(pendingRecordZoneChanges: snapshots.filter { !uploaded.contains(ActivitySyncSchema.snapshotID($0).name) }.map { .saveRecord(ActivitySyncSchema.snapshotID($0)) }
            + deletions.map { .deleteRecord(ActivitySyncSchema.recordID(for: $0)) }
            + obsolete.map { .deleteRecord(CloudRecordID(zoneName: ActivitySyncSchema.zoneName, type: ActivitySyncSchema.contributionRecordType, name: $0)) })
    }

    // MARK: SyncEngineDelegate forwarding

    private func handleEvent(_ event: SyncEngineEvent) async {
        switch event {
        case .stateUpdate(let data):
            try? activity.setLocalValue(data, for: Self.engineStateKey)

        case .fetchedRecordZoneChanges(let modifications, _):
            for record in modifications {
                if record.id.type == ActivitySyncSchema.contributionRecordType,
                   let data = record[encrypted: .payload]?.data,
                   let snapshot = try? JSONDecoder().decode(ActivitySnapshot.self, from: data),
                   record.id == ActivitySyncSchema.snapshotID(snapshot) {
                    try? activity.confirmedSnapshot(snapshot, name: record.id.name)
                    continue
                }
                guard let call = try? ActivitySyncSchema.call(from: record) else { continue }
                remoteInserted.insert(call.id)
                let envelope = record[encrypted: .text]?.data.flatMap { try? JSONDecoder().decode(ActivityCallEnvelope.self, from: $0) }
                let inserted = (try? activity.insert(call, sequence: envelope?.sequence, month: envelope?.month)) ?? false
                if !inserted {
                    remoteInserted.remove(call.id)
                }
            }
            _ = try? activity.pruneCallsOlderThan()
            await enqueueRetentionChanges()

        case .sentDatabaseChanges(let savedZones, _, _, _):
            if savedZones.contains(ActivitySyncSchema.zoneName) {
                try? activity.setLocalValue(Data([1]), for: Self.zoneCreatedKey)
            }

        case .sentRecordZoneChanges(let saved, let failedSaves, let deleted, let failedDeletes):
            for record in saved where record.id.type == ActivitySyncSchema.contributionRecordType {
                if let data = record[encrypted: .payload]?.data,
                   let snapshot = try? JSONDecoder().decode(ActivitySnapshot.self, from: data) {
                    try? activity.confirmedSnapshot(snapshot, name: record.id.name)
                }
            }
            for id in deleted where id.type == ActivitySyncSchema.contributionRecordType { try? activity.forgetSnapshotName(id.name) }
            for id in deleted where id.type == ActivitySyncSchema.callRecordType {
                if let uuid = UUID(uuidString: id.name) { try? activity.markCloudCallDeleted(uuid) }
            }
            for failure in failedDeletes where failure.code == .unknownItem {
                if failure.recordID.type == ActivitySyncSchema.contributionRecordType { try? activity.forgetSnapshotName(failure.recordID.name) }
                if let uuid = UUID(uuidString: failure.recordID.name) { try? activity.markCloudCallDeleted(uuid) }
            }
            await enqueueRetentionChanges()
            var needsZoneSave = false
            var retryRecords: [PendingRecordZoneChange] = []
            for failure in failedSaves {
                switch failure.code {
                case .zoneNotFound, .userDeletedZone:
                    needsZoneSave = true
                    retryRecords.append(.saveRecord(failure.record.id))
                case .serverRecordChanged:
                    if failure.record.id.type == ActivitySyncSchema.contributionRecordType,
                       let data = failure.serverRecord?[encrypted: .payload]?.data,
                       let snapshot = try? JSONDecoder().decode(ActivitySnapshot.self, from: data),
                       ActivitySyncSchema.snapshotID(snapshot) == failure.record.id {
                        try? activity.confirmedSnapshot(snapshot, name: failure.record.id.name)
                        await enqueueRetentionChanges()
                    }
                    if let serverRecord = failure.serverRecord,
                        let call = try? ActivitySyncSchema.call(from: serverRecord)
                    {
                        remoteInserted.insert(call.id)
                        let inserted = (try? activity.insert(call)) ?? false
                        if !inserted { remoteInserted.remove(call.id) }
                    }
                case .unknownItem, .networkUnavailable, .notAuthenticated, .other:
                    break
                }
            }
            if needsZoneSave {
                try? activity.setLocalValue(nil, for: Self.zoneCreatedKey)
                await engine?.add(pendingDatabaseChanges: [.saveZone(ActivitySyncSchema.zoneName)])
            }
            if !retryRecords.isEmpty {
                await engine?.add(pendingRecordZoneChanges: retryRecords)
            }

        case .accountChange(let change):
            if change == .signIn {
                try? activity.setLocalValue(nil, for: Self.zoneCreatedKey)
                await engine?.add(pendingDatabaseChanges: [.saveZone(ActivitySyncSchema.zoneName)])
                enqueuedInSession.removeAll()
                try? activity.resetUploadedSnapshots()
                await enqueuePendingLocalCalls()
                await enqueueRetentionChanges()
            }
        }
    }

    private func nextRecordZoneChangeBatch(pendingChanges: [PendingRecordZoneChange]) async -> SyncRecordBatch? {
        var recordsToSave: [CloudRecord] = []
        var recordIDsToDelete: [CloudRecordID] = []
        var staleChanges: [PendingRecordZoneChange] = []

        for change in pendingChanges {
            switch change {
            case .saveRecord(let id):
                if id.type == ActivitySyncSchema.contributionRecordType {
                    let snapshots = (try? activity.snapshotsForLocalCalls()) ?? []
                    if let snapshot = snapshots.first(where: { ActivitySyncSchema.snapshotID($0) == id }),
                       let record = try? ActivitySyncSchema.snapshotRecord(snapshot) {
                        recordsToSave.append(record)
                    } else { staleChanges.append(change) }
                    continue
                }
                guard id.zoneName == ActivitySyncSchema.zoneName,
                    id.type == ActivitySyncSchema.callRecordType,
                    let uuid = UUID(uuidString: id.name),
                    let call = try? activity.call(uuid),
                    let record = try? ActivitySyncSchema.record(for: call, contribution: activity.contribution(for: uuid))
                else {
                    staleChanges.append(change)
                    continue
                }
                recordsToSave.append(record)
            case .deleteRecord(let id):
                recordIDsToDelete.append(id)
            }
        }

        if !staleChanges.isEmpty {
            await engine?.remove(pendingRecordZoneChanges: staleChanges)
        }
        guard !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { return nil }
        return SyncRecordBatch(recordsToSave: recordsToSave, recordIDsToDelete: recordIDsToDelete)
    }

    private final class DelegateBridge: SyncEngineDelegate, Sendable {
        private struct WeakOwner {
            weak var value: ActivitySync?
        }

        private let owner: Mutex<WeakOwner>

        init(owner: ActivitySync) {
            self.owner = Mutex(WeakOwner(value: owner))
        }

        func handleEvent(_ event: SyncEngineEvent) async {
            let target = owner.withLock { $0.value }
            await target?.handleEvent(event)
        }

        func nextRecordZoneChangeBatch(pendingChanges: [PendingRecordZoneChange]) async -> SyncRecordBatch? {
            let target = owner.withLock { $0.value }
            return await target?.nextRecordZoneChangeBatch(pendingChanges: pendingChanges)
        }
    }
}
