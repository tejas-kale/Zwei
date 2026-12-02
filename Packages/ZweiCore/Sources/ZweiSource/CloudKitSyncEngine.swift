#if canImport(CloudKit)
    import CloudKit
    import Foundation

    /// Real `CKSyncEngine` implementation of ``SyncEngineDriver`` against Zwei's private CloudKit database.
    ///
    /// Plain fields go through `CKRecord`'s subscript and encrypted fields through `CKRecord.encryptedValues`, so
    /// Source entry content is end-to-end encrypted with the user's iCloud keys whether or not Advanced Data
    /// Protection is enabled.
    public final class CloudKitSyncEngine: SyncEngineDriver, Sendable {
        private let engine: CKSyncEngine
        private let bridge: DelegateBridge

        public init(
            containerIdentifier: String = SourceSyncSchema.containerIdentifier,
            recordType: String = SourceSyncSchema.entryRecordType,
            stateSerialization: Data?,
            delegate: any SyncEngineDelegate
        ) throws {
            let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
            let restoredState = try stateSerialization.map {
                try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
            }
            let bridge = DelegateBridge(delegate: delegate, recordType: recordType)
            let config = CKSyncEngine.Configuration(
                database: database,
                stateSerialization: restoredState,
                delegate: bridge
            )
            self.bridge = bridge
            self.engine = CKSyncEngine(config)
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
            // CKSyncEngine finishes gracefully when released.
        }

        // MARK: Delegate bridge

        private final class DelegateBridge: CKSyncEngineDelegate, Sendable {
            let delegate: any SyncEngineDelegate
            let recordType: String

            init(delegate: any SyncEngineDelegate, recordType: String) {
                self.delegate = delegate
                self.recordType = recordType
            }

            func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
                switch event {
                case .stateUpdate(let update):
                    if let data = try? JSONEncoder().encode(update.stateSerialization) {
                        await delegate.handleEvent(.stateUpdate(data))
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
                    let modifications = fetched.modifications.map { CloudKitSyncEngine.cloudRecord($0.record) }
                    let deletions = fetched.deletions.map {
                        CloudRecordID(
                            zoneName: $0.recordID.zoneID.zoneName,
                            type: $0.recordType,
                            name: $0.recordID.recordName
                        )
                    }
                    await delegate.handleEvent(
                        .fetchedRecordZoneChanges(modifications: modifications, deletions: deletions))
                case .sentRecordZoneChanges(let sent):
                    let saved = sent.savedRecords.map(CloudKitSyncEngine.cloudRecord)
                    let failedSaves = sent.failedRecordSaves.map { failure in
                        FailedRecordSave(
                            record: CloudKitSyncEngine.cloudRecord(failure.record),
                            code: CloudKitSyncEngine.mapError(failure.error),
                            serverRecord: failure.error.serverRecord.map(CloudKitSyncEngine.cloudRecord)
                        )
                    }
                    let deleted = sent.deletedRecordIDs.map {
                        CloudRecordID(
                            zoneName: $0.zoneID.zoneName,
                            type: recordType,
                            name: $0.recordName
                        )
                    }
                    let failedDeletes = sent.failedRecordDeletes.map { id, error in
                        FailedRecordDelete(
                            recordID: CloudRecordID(
                                zoneName: id.zoneID.zoneName,
                                type: recordType,
                                name: id.recordName
                            ),
                            code: CloudKitSyncEngine.mapError(error)
                        )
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
                                type: recordType,
                                name: id.recordName
                            ))
                    case .deleteRecord(let id):
                        guard scope.contains(id) else { return nil }
                        return .deleteRecord(
                            CloudRecordID(
                                zoneName: id.zoneID.zoneName,
                                type: recordType,
                                name: id.recordName
                            ))
                    @unknown default:
                        return nil
                    }
                }
                guard let batch = await delegate.nextRecordZoneChangeBatch(pendingChanges: pending) else { return nil }
                return CKSyncEngine.RecordZoneChangeBatch(
                    recordsToSave: batch.recordsToSave.map(CloudKitSyncEngine.ckRecord),
                    recordIDsToDelete: batch.recordIDsToDelete.map(CloudKitSyncEngine.ckRecordID),
                    atomicByZone: false
                )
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

        private static func ckRecord(_ record: CloudRecord) -> CKRecord {
            let ck = CKRecord(recordType: record.id.type, recordID: ckRecordID(record.id))
            for field in PlainField.allCases {
                ck[field.rawValue] = record[plain: field].map(ckValue)
            }
            for field in EncryptedField.allCases {
                ck.encryptedValues[field.rawValue] = record[encrypted: field].map(ckValue)
            }
            return ck
        }

        private static func cloudRecord(_ ck: CKRecord) -> CloudRecord {
            var record = CloudRecord(
                id: CloudRecordID(
                    zoneName: ck.recordID.zoneID.zoneName,
                    type: ck.recordType,
                    name: ck.recordID.recordName
                ))
            for field in PlainField.allCases {
                record[plain: field] = cloudValue(ck[field.rawValue])
            }
            for field in EncryptedField.allCases {
                record[encrypted: field] = cloudValue(ck.encryptedValues[field.rawValue])
            }
            return record
        }

        private static func ckValue(_ value: CloudValue) -> any __CKRecordObjCValue {
            switch value {
            case .string(let string): string as NSString
            case .int(let int): NSNumber(value: int)
            case .date(let date): date as NSDate
            case .data(let data): data as NSData
            }
        }

        private static func cloudValue(_ value: (any __CKRecordObjCValue)?) -> CloudValue? {
            switch value {
            case let string as String: .string(string)
            case let date as Date: .date(date)
            case let data as Data: .data(data)
            case let number as NSNumber: .int(number.intValue)
            default: nil
            }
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
