import Foundation

/// A zone-level change queued with the sync engine (mirrors `CKSyncEngine.PendingDatabaseChange`).
public enum PendingDatabaseChange: Sendable, Hashable, Codable {
    case saveZone(String)
    case deleteZone(String)
}

/// A record-level change queued with the sync engine (mirrors `CKSyncEngine.PendingRecordZoneChange`).
public enum PendingRecordZoneChange: Sendable, Hashable, Codable {
    case saveRecord(CloudRecordID)
    case deleteRecord(CloudRecordID)
}

/// Sync failure categories relevant to recovery (mirrors `CKError.Code` cases that `CKSyncEngine` delegates handle).
public enum SyncErrorCode: Error, Sendable, Hashable, Codable {
    case zoneNotFound
    case userDeletedZone
    case serverRecordChanged
    case unknownItem
    case networkUnavailable
    case notAuthenticated
    case other(String)
}

/// A record save that failed during `sendChanges`.
public struct FailedRecordSave: Error, Sendable, Hashable {
    public var record: CloudRecord
    public var code: SyncErrorCode
    public var serverRecord: CloudRecord?

    public init(record: CloudRecord, code: SyncErrorCode, serverRecord: CloudRecord? = nil) {
        self.record = record
        self.code = code
        self.serverRecord = serverRecord
    }
}

/// A record delete that failed during `sendChanges`.
public struct FailedRecordDelete: Sendable, Hashable {
    public var recordID: CloudRecordID
    public var code: SyncErrorCode

    public init(recordID: CloudRecordID, code: SyncErrorCode) {
        self.recordID = recordID
        self.code = code
    }
}

/// A zone save that failed during `sendChanges`.
public struct FailedZoneSave: Sendable, Hashable {
    public var zoneName: String
    public var code: SyncErrorCode

    public init(zoneName: String, code: SyncErrorCode) {
        self.zoneName = zoneName
        self.code = code
    }
}

/// A zone delete that failed during `sendChanges`.
public struct FailedZoneDelete: Sendable, Hashable {
    public var zoneName: String
    public var code: SyncErrorCode

    public init(zoneName: String, code: SyncErrorCode) {
        self.zoneName = zoneName
        self.code = code
    }
}

/// iCloud account transitions delivered by `CKSyncEngine`.
public enum SyncAccountChange: Sendable, Hashable {
    case signIn
    case signOut
    case switchAccounts
}

/// Events delivered from a `CKSyncEngine`-shaped driver to its delegate.
public enum SyncEngineEvent: Sendable {
    /// Serialised sync engine state; must be persisted immediately in per-device local storage.
    case stateUpdate(Data)
    /// Records fetched from the cloud since the last fetch.
    case fetchedRecordZoneChanges(modifications: [CloudRecord], deletions: [CloudRecordID])
    /// Results of sending pending record changes.
    case sentRecordZoneChanges(
        saved: [CloudRecord], failedSaves: [FailedRecordSave], deleted: [CloudRecordID],
        failedDeletes: [FailedRecordDelete])
    /// Results of sending pending zone changes.
    case sentDatabaseChanges(
        savedZones: [String], failedZoneSaves: [FailedZoneSave], deletedZones: [String],
        failedZoneDeletes: [FailedZoneDelete])
    /// The user signed in, signed out or switched iCloud accounts.
    case accountChange(SyncAccountChange)
}

/// One batch of records to upload or delete, returned by ``SyncEngineDelegate/nextRecordZoneChangeBatch(pendingChanges:)``.
public struct SyncRecordBatch: Sendable, Hashable {
    public var recordsToSave: [CloudRecord]
    public var recordIDsToDelete: [CloudRecordID]

    public init(recordsToSave: [CloudRecord] = [], recordIDsToDelete: [CloudRecordID] = []) {
        self.recordsToSave = recordsToSave
        self.recordIDsToDelete = recordIDsToDelete
    }
}

/// Delegate callbacks shaped like `CKSyncEngineDelegate`.
public protocol SyncEngineDelegate: Sendable {
    func handleEvent(_ event: SyncEngineEvent) async
    func nextRecordZoneChangeBatch(pendingChanges: [PendingRecordZoneChange]) async -> SyncRecordBatch?
}

/// A `CKSyncEngine`-shaped driver. ``CloudKitSyncEngine`` wraps Apple's `CKSyncEngine`; ``FakeSyncEngine`` is the
/// in-memory fake that sync tests run against.
public protocol SyncEngineDriver: Sendable {
    func add(pendingDatabaseChanges: [PendingDatabaseChange]) async
    func add(pendingRecordZoneChanges: [PendingRecordZoneChange]) async
    func remove(pendingDatabaseChanges: [PendingDatabaseChange]) async
    func remove(pendingRecordZoneChanges: [PendingRecordZoneChange]) async
    func fetchChanges() async throws
    func sendChanges() async throws
    func stop() async
}

/// Builds a ``SyncEngineDriver`` from previously persisted state serialization (if any) and a delegate.
public typealias SyncEngineFactory =
    @Sendable (_ stateSerialization: Data?, _ delegate: any SyncEngineDelegate) throws -> any SyncEngineDriver
