import Foundation
import Synchronization
import ZweiDomain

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

    static func contributionID(_ id: UUID) -> CloudRecordID {
        CloudRecordID(zoneName: zoneName, type: contributionRecordType, name: "contribution-" + id.uuidString)
    }

    static func contributionRecord(_ contribution: ActivityContribution) throws -> CloudRecord {
        var record = CloudRecord(id: contributionID(contribution.id))
        record[encrypted: .payload] = .data(try JSONEncoder().encode(contribution))
        return record
    }

    public static func recordID(for id: UUID) -> CloudRecordID {
        CloudRecordID(zoneName: zoneName, type: callRecordType, name: id.uuidString)
    }

    /// Encodes an ``ActivityCall`` as a ``CloudRecord``, putting minimal envelope metadata in plain fields and the
    /// entire Call payload in end-to-end encrypted fields.
    public static func record(for call: ActivityCall) throws -> CloudRecord {
        var record = CloudRecord(id: recordID(for: call.id))
        record[plain: .kind] = .string(callRecordType)
        record[plain: .writtenAt] = .date(call.startedAt)
        record[plain: .device] = .string(call.device.rawValue)
        record[encrypted: .payload] = .data(try JSONEncoder().encode(call))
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
        let contributions = (try? activity.pendingContributions()) ?? []
        let deletions = (try? activity.expiredCallIDs()) ?? []
        await engine.add(pendingRecordZoneChanges: contributions.map { .saveRecord(ActivitySyncSchema.contributionID($0.id)) }
            + deletions.map { .deleteRecord(ActivitySyncSchema.recordID(for: $0)) })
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
                   let contribution = try? JSONDecoder().decode(ActivityContribution.self, from: data),
                   record.id == ActivitySyncSchema.contributionID(contribution.id) {
                    try? activity.insertContribution(contribution)
                    continue
                }
                guard let call = try? ActivitySyncSchema.call(from: record) else { continue }
                remoteInserted.insert(call.id)
                let inserted = (try? activity.insert(call)) ?? false
                if !inserted {
                    remoteInserted.remove(call.id)
                }
            }
            try? activity.pruneCallsOlderThan()
            await enqueueRetentionChanges()

        case .sentDatabaseChanges(let savedZones, _, _, _):
            if savedZones.contains(ActivitySyncSchema.zoneName) {
                try? activity.setLocalValue(Data([1]), for: Self.zoneCreatedKey)
            }

        case .sentRecordZoneChanges(let saved, let failedSaves, let deleted, let failedDeletes):
            for record in saved where record.id.type == ActivitySyncSchema.contributionRecordType {
                if let id = UUID(uuidString: String(record.id.name.dropFirst("contribution-".count))) {
                    try? activity.markContributionUploaded(id)
                }
            }
            for id in deleted where id.type == ActivitySyncSchema.callRecordType {
                if let uuid = UUID(uuidString: id.name) { try? activity.markCloudCallDeleted(uuid) }
            }
            for failure in failedDeletes where failure.code == .unknownItem {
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
                       let id = UUID(uuidString: String(failure.record.id.name.dropFirst("contribution-".count))) {
                        try? activity.markContributionUploaded(id)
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
                await enqueuePendingLocalCalls()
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
                    let contributions = (try? activity.pendingContributions()) ?? []
                    if let contribution = contributions.first(where: { ActivitySyncSchema.contributionID($0.id) == id }),
                       let record = try? ActivitySyncSchema.contributionRecord(contribution) {
                        recordsToSave.append(record)
                    } else { staleChanges.append(change) }
                    continue
                }
                guard id.zoneName == ActivitySyncSchema.zoneName,
                    id.type == ActivitySyncSchema.callRecordType,
                    let uuid = UUID(uuidString: id.name),
                    let call = try? activity.call(uuid),
                    let record = try? ActivitySyncSchema.record(for: call)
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
