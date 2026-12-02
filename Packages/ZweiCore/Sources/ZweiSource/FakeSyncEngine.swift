import Foundation

/// In-memory CloudKit server shared by ``FakeSyncEngine`` instances in tests, replacing v1's in-memory cloud database.
public actor FakeSyncServer {
    private enum Change: Sendable {
        case saved(CloudRecord)
        case deleted(CloudRecordID)
    }

    private struct ZoneState: Sendable {
        var records: [String: CloudRecord] = [:]
        var log: [(seq: Int, change: Change)] = []
    }

    private var zonesByName: [String: ZoneState] = [:]
    private var nextSequence = 1

    public init() {}

    /// Builds a ``SyncEngineFactory`` that creates ``FakeSyncEngine`` instances connected to this server.
    public nonisolated func engineFactory() -> SyncEngineFactory {
        { stateSerialization, delegate in
            try FakeSyncEngine(server: self, stateSerialization: stateSerialization, delegate: delegate)
        }
    }

    // MARK: Inspection and seeding for tests

    /// Names of all zones currently on the server.
    public func zones() -> Set<String> {
        Set(zonesByName.keys)
    }

    /// All records currently stored in `zone`.
    public func records(inZone zone: String) -> [CloudRecord] {
        Array(zonesByName[zone]?.records.values ?? [:].values)
    }

    /// Seeds a zone (creating it if needed) with records, recording them in the zone's change log.
    public func seed(zone: String, records: [CloudRecord]) {
        var state = zonesByName[zone] ?? ZoneState()
        for record in records {
            state.records[record.id.name] = record
            state.log.append((nextSequence, .saved(record)))
            nextSequence += 1
        }
        zonesByName[zone] = state
    }

    // MARK: Server operations called by FakeSyncEngine

    fileprivate func saveZone(_ name: String) -> Result<Void, SyncErrorCode> {
        if zonesByName[name] == nil {
            zonesByName[name] = ZoneState()
        }
        return .success(())
    }

    fileprivate func deleteZone(_ name: String) -> Result<Void, SyncErrorCode> {
        guard zonesByName.removeValue(forKey: name) != nil else {
            return .failure(.zoneNotFound)
        }
        return .success(())
    }

    fileprivate func saveRecord(_ record: CloudRecord) -> Result<CloudRecord, FailedRecordSave> {
        guard var zone = zonesByName[record.id.zoneName] else {
            return .failure(FailedRecordSave(record: record, code: .zoneNotFound))
        }
        if let existing = zone.records[record.id.name], existing != record {
            return .failure(FailedRecordSave(record: record, code: .serverRecordChanged, serverRecord: existing))
        }
        zone.records[record.id.name] = record
        zone.log.append((nextSequence, .saved(record)))
        nextSequence += 1
        zonesByName[record.id.zoneName] = zone
        return .success(record)
    }

    fileprivate func deleteRecord(_ id: CloudRecordID) -> Result<Void, SyncErrorCode> {
        guard var zone = zonesByName[id.zoneName] else {
            return .failure(.zoneNotFound)
        }
        guard zone.records.removeValue(forKey: id.name) != nil else {
            return .failure(.unknownItem)
        }
        zone.log.append((nextSequence, .deleted(id)))
        nextSequence += 1
        zonesByName[id.zoneName] = zone
        return .success(())
    }

    fileprivate func fetchChanges(
        since cursors: [String: Int]
    ) -> (modifications: [CloudRecord], deletions: [CloudRecordID], newCursors: [String: Int]) {
        var modifications: [CloudRecord] = []
        var deletions: [CloudRecordID] = []
        var updatedCursors = cursors

        for (zoneName, zone) in zonesByName {
            let lastSeq = cursors[zoneName] ?? 0
            var maxSeq = lastSeq
            for entry in zone.log where entry.seq > lastSeq {
                maxSeq = max(maxSeq, entry.seq)
                switch entry.change {
                case .saved(let record):
                    modifications.append(record)
                case .deleted(let id):
                    deletions.append(id)
                }
            }
            updatedCursors[zoneName] = maxSeq
        }
        return (modifications, deletions, updatedCursors)
    }
}

/// A `CKSyncEngine`-shaped fake implementing ``SyncEngineDriver`` against a ``FakeSyncServer``.
///
/// Mirrors `CKSyncEngine`'s state serialization, pending change queues, `nextRecordZoneChangeBatch` callback and
/// event delivery (`.stateUpdate`, `.fetchedRecordZoneChanges`, `.sentRecordZoneChanges`, `.sentDatabaseChanges`,
/// `.accountChange`).
public actor FakeSyncEngine: SyncEngineDriver {
    private struct SerializedState: Codable, Equatable {
        var pendingDatabaseChanges: [PendingDatabaseChange] = []
        var pendingRecordZoneChanges: [PendingRecordZoneChange] = []
        var zoneCursors: [String: Int] = [:]
    }

    private let server: FakeSyncServer
    private let delegate: any SyncEngineDelegate
    private var state: SerializedState

    public init(
        server: FakeSyncServer,
        stateSerialization: Data?,
        delegate: any SyncEngineDelegate
    ) throws {
        self.server = server
        self.delegate = delegate
        if let stateSerialization {
            self.state = try JSONDecoder().decode(SerializedState.self, from: stateSerialization)
        } else {
            self.state = SerializedState()
        }
    }

    public func add(pendingDatabaseChanges: [PendingDatabaseChange]) async {
        var changed = false
        for change in pendingDatabaseChanges where !state.pendingDatabaseChanges.contains(change) {
            state.pendingDatabaseChanges.append(change)
            changed = true
        }
        if changed { await emitStateUpdate() }
    }

    public func add(pendingRecordZoneChanges: [PendingRecordZoneChange]) async {
        var changed = false
        for change in pendingRecordZoneChanges where !state.pendingRecordZoneChanges.contains(change) {
            state.pendingRecordZoneChanges.append(change)
            changed = true
        }
        if changed { await emitStateUpdate() }
    }

    public func remove(pendingDatabaseChanges: [PendingDatabaseChange]) async {
        let before = state.pendingDatabaseChanges.count
        state.pendingDatabaseChanges.removeAll { pendingDatabaseChanges.contains($0) }
        if state.pendingDatabaseChanges.count != before { await emitStateUpdate() }
    }

    public func remove(pendingRecordZoneChanges: [PendingRecordZoneChange]) async {
        let before = state.pendingRecordZoneChanges.count
        state.pendingRecordZoneChanges.removeAll { pendingRecordZoneChanges.contains($0) }
        if state.pendingRecordZoneChanges.count != before { await emitStateUpdate() }
    }

    public func sendChanges() async throws {
        // 1. Send pending database changes (zone saves / deletes).
        if !state.pendingDatabaseChanges.isEmpty {
            let changes = state.pendingDatabaseChanges
            state.pendingDatabaseChanges = []
            var savedZones: [String] = []
            var failedZoneSaves: [FailedZoneSave] = []
            var deletedZones: [String] = []
            var failedZoneDeletes: [FailedZoneDelete] = []

            for change in changes {
                switch change {
                case .saveZone(let name):
                    switch await server.saveZone(name) {
                    case .success: savedZones.append(name)
                    case .failure(let code): failedZoneSaves.append(FailedZoneSave(zoneName: name, code: code))
                    }
                case .deleteZone(let name):
                    switch await server.deleteZone(name) {
                    case .success: deletedZones.append(name)
                    case .failure(let code): failedZoneDeletes.append(FailedZoneDelete(zoneName: name, code: code))
                    }
                }
            }
            await emitStateUpdate()
            await delegate.handleEvent(
                .sentDatabaseChanges(
                    savedZones: savedZones, failedZoneSaves: failedZoneSaves,
                    deletedZones: deletedZones, failedZoneDeletes: failedZoneDeletes))
        }

        // 2. Ask the delegate for record batches and send them.
        while !state.pendingRecordZoneChanges.isEmpty {
            let pending = state.pendingRecordZoneChanges
            guard let batch = await delegate.nextRecordZoneChangeBatch(pendingChanges: pending),
                !batch.recordsToSave.isEmpty || !batch.recordIDsToDelete.isEmpty
            else { break }

            // Remove the items we are attempting from pending (mirroring CKSyncEngine, which removes attempted items
            // and lets the delegate re-add on recoverable errors like zoneNotFound).
            let attemptedSaves = Set(batch.recordsToSave.map(\.id))
            let attemptedDeletes = Set(batch.recordIDsToDelete)
            state.pendingRecordZoneChanges.removeAll { change in
                switch change {
                case .saveRecord(let id): attemptedSaves.contains(id)
                case .deleteRecord(let id): attemptedDeletes.contains(id)
                }
            }

            var saved: [CloudRecord] = []
            var failedSaves: [FailedRecordSave] = []
            var deleted: [CloudRecordID] = []
            var failedDeletes: [FailedRecordDelete] = []

            for record in batch.recordsToSave {
                switch await server.saveRecord(record) {
                case .success(let stored): saved.append(stored)
                case .failure(let failure): failedSaves.append(failure)
                }
            }
            for id in batch.recordIDsToDelete {
                switch await server.deleteRecord(id) {
                case .success: deleted.append(id)
                case .failure(let code): failedDeletes.append(FailedRecordDelete(recordID: id, code: code))
                }
            }

            await emitStateUpdate()
            await delegate.handleEvent(
                .sentRecordZoneChanges(
                    saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes))
            // Break if a delegate re-added the exact same items (for example after zoneNotFound) so one sendChanges()
            // call does not spin infinitely.
            if !failedSaves.isEmpty || !failedDeletes.isEmpty { break }
        }
    }

    public func fetchChanges() async throws {
        let result = await server.fetchChanges(since: state.zoneCursors)
        if result.newCursors != state.zoneCursors {
            state.zoneCursors = result.newCursors
            await emitStateUpdate()
        }
        if !result.modifications.isEmpty || !result.deletions.isEmpty {
            await delegate.handleEvent(
                .fetchedRecordZoneChanges(modifications: result.modifications, deletions: result.deletions))
        }
    }

    public func simulateAccountChange(_ change: SyncAccountChange) async {
        await delegate.handleEvent(.accountChange(change))
    }

    public func stop() async {}

    private func emitStateUpdate() async {
        if let data = try? JSONEncoder().encode(state) {
            await delegate.handleEvent(.stateUpdate(data))
        }
    }
}
