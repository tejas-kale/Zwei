#if canImport(CloudKit)
    import CloudKit
    import Foundation
    import Synchronization
    import os

    /// Real `CKSyncEngine` implementation of ``SyncEngineDriver`` against Zwei's private CloudKit database.
    ///
    /// Plain fields go through `CKRecord`'s subscript and encrypted fields through `CKRecord.encryptedValues`, so
    /// Source entry content is end-to-end encrypted with the user's iCloud keys whether or not Advanced Data
    /// Protection is enabled.
    public final class CloudKitSyncEngine: SyncEngineDriver, Sendable {
        private let engine: CKSyncEngine
        private let bridge: DelegateBridge

        private struct PersistedState: Codable {
            var version = 1
            var engineState: Data?
            var pendingAssetFetches: Set<CloudRecordID>
        }

        public init(
            containerIdentifier: String = SourceSyncSchema.containerIdentifier,
            recordType: String = SourceSyncSchema.entryRecordType,
            stateSerialization: Data?,
            delegate: any SyncEngineDelegate
        ) throws {
            let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
            let saved = stateSerialization.flatMap { try? JSONDecoder().decode(PersistedState.self, from: $0) }
            let engineData = saved.map { $0.engineState } ?? stateSerialization
            let restoredState = try engineData.map {
                try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
            }
            let bridge = DelegateBridge(delegate: delegate, recordType: recordType, database: database,
                state: PersistedState(engineState: engineData, pendingAssetFetches: saved?.pendingAssetFetches ?? []))
            let config = CKSyncEngine.Configuration(
                database: database,
                stateSerialization: restoredState,
                delegate: bridge
            )
            self.bridge = bridge
            self.engine = CKSyncEngine(config)
            bridge.startAssetRecovery()
        }

        /// Factory for wiring ``SourceSync`` or ``ActivitySync`` to Apple's `CKSyncEngine`.
        public static func factory(
            containerIdentifier: String = SourceSyncSchema.containerIdentifier,
            recordType: String = SourceSyncSchema.entryRecordType
        ) -> SyncEngineFactory {
            { stateSerialization, delegate in
                try CloudKitSyncEngine(
                    containerIdentifier: containerIdentifier,
                    recordType: recordType,
                    stateSerialization: stateSerialization,
                    delegate: delegate
                )
            }
        }

        public func add(pendingDatabaseChanges: [PendingDatabaseChange]) async {
            engine.state.add(pendingDatabaseChanges: pendingDatabaseChanges.map(Self.ckDatabaseChange))
        }

        public func add(pendingRecordZoneChanges: [PendingRecordZoneChange]) async {
            engine.state.add(pendingRecordZoneChanges: pendingRecordZoneChanges.map(Self.ckRecordChange))
        }

        public func remove(pendingDatabaseChanges: [PendingDatabaseChange]) async {
            engine.state.remove(pendingDatabaseChanges: pendingDatabaseChanges.map(Self.ckDatabaseChange))
        }

        public func remove(pendingRecordZoneChanges: [PendingRecordZoneChange]) async {
            engine.state.remove(pendingRecordZoneChanges: pendingRecordZoneChanges.map(Self.ckRecordChange))
        }

        public func fetchChanges() async throws {
            try await engine.fetchChanges()
        }

        public func sendChanges() async throws {
            try await engine.sendChanges()
        }

        public func stop() async {
            bridge.stopAssetRecovery()
            // CKSyncEngine finishes gracefully when released.
        }

        // MARK: Delegate bridge

        private final class DelegateBridge: CKSyncEngineDelegate, Sendable {
            let delegate: any SyncEngineDelegate
            let recordType: String
            private let database: CKDatabase
            private let persisted: Mutex<PersistedState>
            private let assetRecovery = Mutex<Task<Void, Never>?>(nil)
            private let assetFiles = Mutex<[CKRecord.ID: CloudKitAssetFiles]>([:])
            private let logger = Logger(subsystem: "com.tejaskale.zwei", category: "CloudKitSyncEngine")

            private func type(for id: CKRecord.ID) -> String {
                if recordType == SourceSyncSchema.entryRecordType {
                    return SourceSyncSchema.recordType(forRecordName: id.recordName)
                }
                if recordType == ActivitySyncSchema.callRecordType, id.recordName.hasPrefix("contribution-") {
                    return "ActivityContribution"
                }
                return recordType
            }

            init(delegate: any SyncEngineDelegate, recordType: String, database: CKDatabase, state: PersistedState) {
                self.delegate = delegate
                self.recordType = recordType
                self.database = database
                persisted = Mutex(state)
            }

            private func persistState() async {
                if let data = persisted.withLock({ try? JSONEncoder().encode($0) }) {
                    await delegate.handleEvent(.stateUpdate(data))
                }
            }

            func stopAssetRecovery() {
                assetRecovery.withLock { $0?.cancel(); $0 = nil }
            }

            func startAssetRecovery() {
                guard !persisted.withLock({ $0.pendingAssetFetches.isEmpty }) else { return }
                assetRecovery.withLock { task in
                    guard task == nil else { return }
                    task = Task { [weak self] in
                        while !Task.isCancelled {
                            guard let self else { return }
                            if await self.retryAssetFetches() { break }
                            try? await Task.sleep(for: .seconds(5))
                        }
                        self?.assetRecovery.withLock { $0 = nil }
                    }
                }
            }

            /// CKSyncEngine may advance its token even when a downloaded asset file cannot be read. Persist the
            /// affected IDs separately, then re-fetch full records until their content is safely delivered.
            private func retryAssetFetches() async -> Bool {
                let pending = persisted.withLock { $0.pendingAssetFetches }
                for id in pending {
                    if Task.isCancelled { return true }
                    do {
                        let ck = try await database.record(for: CloudKitSyncEngine.ckRecordID(id))
                        let record = try CloudKitSyncEngine.cloudRecord(ck)
                        if Task.isCancelled { return true }
                        await delegate.handleEvent(.fetchedRecordZoneChanges(modifications: [record], deletions: []))
                        _ = persisted.withLock { $0.pendingAssetFetches.remove(id) }
                    } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                        // A record deleted by Forget no longer needs fetching.
                        _ = persisted.withLock { $0.pendingAssetFetches.remove(id) }
                    } catch {
                        logger.error("Asset retrieval is still pending; retaining its record ID for retry")
                    }
                }
                await persistState()
                return persisted.withLock { $0.pendingAssetFetches.isEmpty }
            }

            func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
                switch event {
                case .stateUpdate(let update):
                    if let data = try? JSONEncoder().encode(update.stateSerialization) {
                        persisted.withLock { $0.engineState = data }
                        await persistState()
                    }
                case .accountChange(let change):
                    let mapped: SyncAccountChange =
                        switch change.changeType {
                        case .signIn: .signIn
                        case .signOut: .signOut
                        case .switchAccounts: .switchAccounts
                        @unknown default: .signIn
                        }
                    await delegate.handleEvent(.accountChange(mapped))
                case .fetchedRecordZoneChanges(let fetched):
                    let modifications = fetched.modifications.compactMap { modification -> CloudRecord? in
                        do { return try CloudKitSyncEngine.cloudRecord(modification.record) }
                        catch {
                            let id = modification.record.recordID
                            _ = persisted.withLock { $0.pendingAssetFetches.insert(CloudRecordID(
                                zoneName: id.zoneID.zoneName, type: modification.record.recordType, name: id.recordName)) }
                            logger.error("Downloaded asset could not be read; retaining its record ID for retry")
                            return nil
                        }
                    }
                    let deletions = fetched.deletions.map {
                        CloudRecordID(
                            zoneName: $0.recordID.zoneID.zoneName,
                            type: $0.recordType,
                            name: $0.recordID.recordName
                        )
                    }
                    await delegate.handleEvent(
                        .fetchedRecordZoneChanges(modifications: modifications, deletions: deletions))
                    await persistState()
                    startAssetRecovery()
                case .sentRecordZoneChanges(let sent):
                    let saved = sent.savedRecords.compactMap { try? CloudKitSyncEngine.cloudRecord($0) }
                    let failedSaves = sent.failedRecordSaves.map { failure in
                        FailedRecordSave(
                            record: (try? CloudKitSyncEngine.cloudRecord(failure.record)) ?? CloudRecord(id: CloudRecordID(
                                zoneName: failure.record.recordID.zoneID.zoneName, type: failure.record.recordType,
                                name: failure.record.recordID.recordName)),
                            code: CloudKitSyncEngine.mapError(failure.error),
                            serverRecord: failure.error.serverRecord.flatMap { try? CloudKitSyncEngine.cloudRecord($0) }
                        )
                    }
                    let deleted = sent.deletedRecordIDs.map {
                        CloudRecordID(
                            zoneName: $0.zoneID.zoneName,
                            type: type(for: $0),
                            name: $0.recordName
                        )
                    }
                    let failedDeletes = sent.failedRecordDeletes.map { id, error in
                        FailedRecordDelete(
                            recordID: CloudRecordID(
                                zoneName: id.zoneID.zoneName,
                                type: type(for: id),
                                name: id.recordName
                            ),
                            code: CloudKitSyncEngine.mapError(error)
                        )
                    }
                    assetFiles.withLock { files in
                        for record in sent.savedRecords { files[record.recordID] = nil }
                        for failure in sent.failedRecordSaves { files[failure.record.recordID] = nil }
                    }
                    await delegate.handleEvent(
                        .sentRecordZoneChanges(
                            saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes))
                case .sentDatabaseChanges(let sent):
                    let savedZones = sent.savedZones.map(\.zoneID.zoneName)
                    let failedZoneSaves = sent.failedZoneSaves.map {
                        FailedZoneSave(zoneName: $0.zone.zoneID.zoneName, code: CloudKitSyncEngine.mapError($0.error))
                    }
                    let deletedZones = sent.deletedZoneIDs.map(\.zoneName)
                    let failedZoneDeletes = sent.failedZoneDeletes.map { id, error in
                        FailedZoneDelete(zoneName: id.zoneName, code: CloudKitSyncEngine.mapError(error))
                    }
                    await delegate.handleEvent(
                        .sentDatabaseChanges(
                            savedZones: savedZones, failedZoneSaves: failedZoneSaves, deletedZones: deletedZones,
                            failedZoneDeletes: failedZoneDeletes))
                case .fetchedDatabaseChanges, .willFetchChanges, .willFetchRecordZoneChanges,
                    .didFetchRecordZoneChanges, .didFetchChanges, .willSendChanges, .didSendChanges:
                    break
                @unknown default:
                    break
                }
            }

            func nextRecordZoneChangeBatch(
                _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
            ) async -> CKSyncEngine.RecordZoneChangeBatch? {
                let scope = context.options.scope
                let pending = syncEngine.state.pendingRecordZoneChanges.compactMap { change -> PendingRecordZoneChange? in
                    switch change {
                    case .saveRecord(let id):
                        guard scope.contains(id) else { return nil }
                        return .saveRecord(
                            CloudRecordID(
                                zoneName: id.zoneID.zoneName,
                                type: type(for: id),
                                name: id.recordName
                            ))
                    case .deleteRecord(let id):
                        guard scope.contains(id) else { return nil }
                        return .deleteRecord(
                            CloudRecordID(
                                zoneName: id.zoneID.zoneName,
                                type: type(for: id),
                                name: id.recordName
                            ))
                    @unknown default:
                        return nil
                    }
                }
                guard let batch = await delegate.nextRecordZoneChangeBatch(pendingChanges: pending) else { return nil }
                do {
                    var records: [CKRecord] = []
                    for record in batch.recordsToSave {
                        let files = CloudKitAssetFiles()
                        let ck = try CloudKitSyncEngine.ckRecord(record, assets: files)
                        assetFiles.withLock { $0[ck.recordID] = files }
                        records.append(ck)
                    }
                    return CKSyncEngine.RecordZoneChangeBatch(
                        recordsToSave: records,
                        recordIDsToDelete: batch.recordIDsToDelete.map(CloudKitSyncEngine.ckRecordID),
                        atomicByZone: false)
                } catch {
                    assetFiles.withLock { files in
                        for record in batch.recordsToSave { files[CloudKitSyncEngine.ckRecordID(record.id)] = nil }
                    }
                    logger.error("Asset staging failed; retaining pending changes: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
        }

        // MARK: Mapping

        private static func zoneID(_ name: String) -> CKRecordZone.ID {
            CKRecordZone.ID(zoneName: name, ownerName: CKCurrentUserDefaultName)
        }

        private static func ckRecordID(_ id: CloudRecordID) -> CKRecord.ID {
            CKRecord.ID(recordName: id.name, zoneID: zoneID(id.zoneName))
        }

        private static func ckDatabaseChange(_ change: PendingDatabaseChange) -> CKSyncEngine.PendingDatabaseChange {
            switch change {
            case .saveZone(let name): .saveZone(CKRecordZone(zoneID: zoneID(name)))
            case .deleteZone(let name): .deleteZone(zoneID(name))
            }
        }

        private static func ckRecordChange(_ change: PendingRecordZoneChange) -> CKSyncEngine.PendingRecordZoneChange {
            switch change {
            case .saveRecord(let id): .saveRecord(ckRecordID(id))
            case .deleteRecord(let id): .deleteRecord(ckRecordID(id))
            }
        }

        private static func ckRecord(_ record: CloudRecord, assets: CloudKitAssetFiles) throws -> CKRecord {
            let ck = CKRecord(recordType: record.id.type, recordID: ckRecordID(record.id))
            try CloudKitValueCodec.write(
                plain: Dictionary(uniqueKeysWithValues: record.plain.map { ($0.key.rawValue, $0.value) }),
                encrypted: Dictionary(uniqueKeysWithValues: record.encrypted.map { ($0.key.rawValue, $0.value) }),
                to: ck, assets: assets)
            return ck
        }

        private static func cloudRecord(_ ck: CKRecord) throws -> CloudRecord {
            var record = CloudRecord(id: CloudRecordID(zoneName: ck.recordID.zoneID.zoneName,
                                                      type: ck.recordType, name: ck.recordID.recordName))
            let fields = try CloudKitValueCodec.read(ck)
            for field in PlainField.allCases { record[plain: field] = fields.plain[field.rawValue] }
            for field in EncryptedField.allCases { record[encrypted: field] = fields.encrypted[field.rawValue] }
            return record
        }

        private static func mapError(_ error: CKError) -> SyncErrorCode {
            switch error.code {
            case .zoneNotFound: .zoneNotFound
            case .userDeletedZone: .userDeletedZone
            case .serverRecordChanged: .serverRecordChanged
            case .unknownItem: .unknownItem
            case .networkUnavailable, .networkFailure: .networkUnavailable
            case .notAuthenticated: .notAuthenticated
            default: .other(error.localizedDescription)
            }
        }
    }
#endif
