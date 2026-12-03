import Foundation
import Synchronization
import ZweiDomain
import ZweiSource

#if canImport(CloudKit)
    import CloudKit
#endif

/// CloudKit layout for Zwei's long-term memory: one encrypted record per Topic note and one for Core, plus one
/// lease record for the Writer.
public enum MemoryCloudSchema {
    /// The private-database zone holding Topic notes, Core and the Writer lease.
    public static let zoneName = "Memory"
    /// Record type for Topic notes and Core.
    public static let noteRecordType = "TopicNote"
    /// Record type for the Writer's distributed lease and cursor.
    public static let leaseRecordType = "WriterLease"
    /// Singleton record name for the Writer lease.
    public static let leaseRecordName = "writer-lease"
}

/// One CloudKit record in the Memory zone, keeping plain metadata and end-to-end encrypted fields apart.
public struct MemoryCloudRecord: Sendable, Hashable {
    public var recordType: String
    public var id: String
    /// Optimistic concurrency version tag (`CKRecord.recordChangeTag`). `nil` for a brand-new record.
    public var changeTag: String?
    /// Archived CloudKit system fields (`CKRecord.encodeSystemFields`) so `.ifServerRecordUnchanged` carries the
    /// exact server change tag back to CloudKit.
    public var systemFields: Data?
    /// Plain metadata fields (timestamps, flags, lease envelope). Never user or note content.
    public var plain: [String: CloudValue]
    /// End-to-end encrypted fields (`CKRecord.encryptedValues`). All note titles and bodies live here.
    public var encrypted: [String: CloudValue]
    /// Explicit removals are needed when restoring a CKRecord from system fields for a CAS update.
    public var removedPlainFields: Set<String>
    public var removedEncryptedFields: Set<String>

    public init(
        recordType: String,
        id: String,
        changeTag: String? = nil,
        systemFields: Data? = nil,
        plain: [String: CloudValue] = [:],
        encrypted: [String: CloudValue] = [:],
        removedPlainFields: Set<String> = [], removedEncryptedFields: Set<String> = []
    ) {
        self.recordType = recordType
        self.id = id
        self.changeTag = changeTag
        self.systemFields = systemFields
        self.plain = plain
        self.encrypted = encrypted
        self.removedPlainFields = removedPlainFields
        self.removedEncryptedFields = removedEncryptedFields
    }
}

/// Errors thrown by ``MemoryCloudDatabase``.
public enum MemoryCloudError: Error, Sendable, Equatable, LocalizedError {
    /// The server holds a newer version of the record (CloudKit `CKError.serverRecordChanged`).
    case serverRecordChanged(serverRecord: MemoryCloudRecord)
    /// The requested record does not exist.
    case notFound
    /// Transient network or service failure.
    case networkFailure(String)
    /// Any other storage error.
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .serverRecordChanged(let record):
            "Record \(record.recordType)/\(record.id) changed on the server."
        case .notFound:
            "Memory record not found."
        case .networkFailure(let detail):
            "CloudKit network failure: \(detail)"
        case .other(let detail):
            "Memory storage error: \(detail)"
        }
    }
}

/// Seam for CloudKit persistence of Topic notes, Core and the Writer lease, with `.ifServerRecordUnchanged` semantics.
public protocol MemoryCloudDatabase: Sendable {
    func fetch(recordType: String, id: String) async throws -> MemoryCloudRecord?
    func fetchAll(recordType: String) async throws -> [MemoryCloudRecord]
    func saveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord
    func delete(recordType: String, id: String) async throws
}

/// In-memory ``MemoryCloudDatabase`` for tests and previews.
///
/// Implements exact `.ifServerRecordUnchanged` conflict detection and can be shared across multiple simulated devices.
public final class InMemoryMemoryCloudDatabase: MemoryCloudDatabase, Sendable {
    private struct Key: Hashable, Sendable {
        var recordType: String
        var id: String
    }

    private struct State: Sendable {
        var records: [Key: MemoryCloudRecord] = [:]
        var nextVersion: Int = 1
        var saveCount: Int = 0
        var injectedSaveError: MemoryCloudError?
        var injectedFetchError: MemoryCloudError?
    }

    private let state = Mutex(State())

    public init() {}

    /// Injects an error to be thrown on the next `saveIfUnchanged` call (or clears it when `nil`).
    public func setNextSaveError(_ error: MemoryCloudError?) {
        state.withLock { $0.injectedSaveError = error }
    }

    /// Injects an error to be thrown on the next `fetch` / `fetchAll` call (or clears it when `nil`).
    public func setNextFetchError(_ error: MemoryCloudError?) {
        state.withLock { $0.injectedFetchError = error }
    }

    /// Number of successful saves performed so far.
    public var saveCount: Int { state.withLock { $0.saveCount } }

    /// Returns a snapshot of the stored record for inspection in tests.
    public func storedRecord(recordType: String, id: String) -> MemoryCloudRecord? {
        state.withLock { $0.records[Key(recordType: recordType, id: id)] }
    }

    public func fetch(recordType: String, id: String) async throws -> MemoryCloudRecord? {
        try state.withLock { state in
            if let error = state.injectedFetchError {
                state.injectedFetchError = nil
                throw error
            }
            return state.records[Key(recordType: recordType, id: id)]
        }
    }

    public func fetchAll(recordType: String) async throws -> [MemoryCloudRecord] {
        try state.withLock { state in
            if let error = state.injectedFetchError {
                state.injectedFetchError = nil
                throw error
            }
            return state.records.values
                .filter { $0.recordType == recordType }
                .sorted { $0.id < $1.id }
        }
    }

    public func saveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord {
        try state.withLock { state in
            if let error = state.injectedSaveError {
                state.injectedSaveError = nil
                throw error
            }
            let key = Key(recordType: record.recordType, id: record.id)
            if let existing = state.records[key] {
                if record.changeTag != existing.changeTag {
                    throw MemoryCloudError.serverRecordChanged(serverRecord: existing)
                }
            } else if record.changeTag != nil {
                // Saving an update against a deleted record is a conflict.
                throw MemoryCloudError.notFound
            }
            var saved = record
            saved.changeTag = "v\(state.nextVersion)"
            state.nextVersion += 1
            state.saveCount += 1
            state.records[key] = saved
            return saved
        }
    }

    public func delete(recordType: String, id: String) async throws {
        _ = state.withLock { state in
            state.records.removeValue(forKey: Key(recordType: recordType, id: id))
        }
    }
}

#if canImport(CloudKit)
    /// Real CloudKit private-database implementation of ``MemoryCloudDatabase``.
    ///
    /// Uses `CKRecord.encryptedValues` for all Topic note and Core content, and `CKModifyRecordsOperation` with
    /// `savePolicy = .ifServerRecordUnchanged` so hand edits, Forget and competing leases are never silently overwritten.
    public final class CloudKitMemoryDatabase: MemoryCloudDatabase, Sendable {
        private let containerIdentifier: String
        private let zoneID: CKRecordZone.ID

        public init(
            containerIdentifier: String = SourceSyncSchema.containerIdentifier,
            zoneName: String = MemoryCloudSchema.zoneName
        ) {
            self.containerIdentifier = containerIdentifier
            self.zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        }

        private var database: CKDatabase {
            CKContainer(identifier: containerIdentifier).privateCloudDatabase
        }

        private func ensureZone() async throws {
            let zone = CKRecordZone(zoneID: zoneID)
            _ = try await database.save(zone)
        }

        public func fetch(recordType: String, id: String) async throws -> MemoryCloudRecord? {
            let recordID = CKRecord.ID(recordName: id, zoneID: zoneID)
            do {
                let ckRecord = try await database.record(for: recordID)
                return try Self.fromCKRecord(ckRecord)
            } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                return nil
            } catch {
                throw Self.mapError(error)
            }
        }

        public func fetchAll(recordType: String) async throws -> [MemoryCloudRecord] {
            let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
            var results: [MemoryCloudRecord] = []
            do {
                var (matchResults, cursor) = try await database.records(
                    matching: query, inZoneWith: zoneID)
                for (_, result) in matchResults {
                    if case .success(let record) = result {
                        results.append(try Self.fromCKRecord(record))
                    }
                }
                while let activeCursor = cursor {
                    let next = try await database.records(continuingMatchFrom: activeCursor)
                    for (_, result) in next.matchResults {
                        if case .success(let record) = result {
                            results.append(try Self.fromCKRecord(record))
                        }
                    }
                    cursor = next.queryCursor
                }
                return results
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                return []
            } catch {
                throw Self.mapError(error)
            }
        }

        public func saveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord {
            try await Self.saveCreatingZoneIfMissing(
                save: { try await self.performSaveIfUnchanged(record) },
                ensureZone: { try await self.ensureZone() })
        }

        /// Runs `save`; if CloudKit says the zone does not exist, creates it and saves once more. `save` must throw
        /// raw CloudKit errors: mapping them first hides `.zoneNotFound`, and the zone is never created.
        static func saveCreatingZoneIfMissing(
            save: () async throws -> MemoryCloudRecord,
            ensureZone: () async throws -> Void
        ) async throws -> MemoryCloudRecord {
            do {
                do {
                    return try await save()
                } catch where isZoneNotFound(error) {
                    try await ensureZone()
                    return try await save()
                }
            } catch let error as MemoryCloudError {
                throw error
            } catch {
                throw mapError(error)
            }
        }

        /// True for `.zoneNotFound`, whether CloudKit reports it directly or inside a `.partialFailure`.
        static func isZoneNotFound(_ error: Error) -> Bool {
            guard let ckError = error as? CKError else { return false }
            if ckError.code == .zoneNotFound { return true }
            if ckError.code == .partialFailure, let partial = ckError.partialErrorsByItemID {
                return partial.values.contains { ($0 as? CKError)?.code == .zoneNotFound }
            }
            return false
        }

        private func performSaveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord {
            let assets = CloudKitAssetFiles()
            defer { assets.removeAll() }
            let ckRecord = try Self.toCKRecord(record, zoneID: zoneID, assets: assets)
            let db = database
            return try await withCheckedThrowingContinuation { continuation in
                let operation = CKModifyRecordsOperation(recordsToSave: [ckRecord], recordIDsToDelete: nil)
                operation.savePolicy = .ifServerRecordUnchanged
                operation.isAtomic = true

                let box = Mutex<Result<CKRecord, Error>?>(nil)
                operation.perRecordSaveBlock = { _, result in
                    box.withLock { $0 = result }
                }
                operation.modifyRecordsResultBlock = { opResult in
                    let perRecord = box.withLock { $0 }
                    if let perRecord {
                        switch perRecord {
                        case .success(let saved):
                            do { continuation.resume(returning: try Self.fromCKRecord(saved)) }
                            catch { continuation.resume(throwing: error) }
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    switch opResult {
                    case .success:
                        do { continuation.resume(returning: try Self.fromCKRecord(ckRecord)) }
                        catch { continuation.resume(throwing: error) }
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                db.add(operation)
            }
        }

        public func delete(recordType: String, id: String) async throws {
            let recordID = CKRecord.ID(recordName: id, zoneID: zoneID)
            do {
                _ = try await database.deleteRecord(withID: recordID)
            } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                return
            } catch {
                throw Self.mapError(error)
            }
        }

        // MARK: CKRecord conversion

        private static func toCKRecord(_ record: MemoryCloudRecord, zoneID: CKRecordZone.ID, assets: CloudKitAssetFiles) throws -> CKRecord {
            let ckRecord: CKRecord
            if let data = record.systemFields,
                let coder = try? NSKeyedUnarchiver(forReadingFrom: data)
            {
                coder.requiresSecureCoding = true
                ckRecord = CKRecord(coder: coder) ?? CKRecord(
                    recordType: record.recordType, recordID: CKRecord.ID(recordName: record.id, zoneID: zoneID))
                coder.finishDecoding()
            } else {
                ckRecord = CKRecord(
                    recordType: record.recordType, recordID: CKRecord.ID(recordName: record.id, zoneID: zoneID))
            }

            try CloudKitValueCodec.write(plain: record.plain, encrypted: record.encrypted, to: ckRecord, assets: assets,
                                        removingPlain: record.removedPlainFields, removingEncrypted: record.removedEncryptedFields)
            return ckRecord
        }

        private static func fromCKRecord(_ ckRecord: CKRecord) throws -> MemoryCloudRecord {
            let archiver = NSKeyedArchiver(requiringSecureCoding: true)
            ckRecord.encodeSystemFields(with: archiver)
            archiver.finishEncoding()

            let fields = try CloudKitValueCodec.read(ckRecord)
            return MemoryCloudRecord(
                recordType: ckRecord.recordType,
                id: ckRecord.recordID.recordName,
                changeTag: ckRecord.recordChangeTag,
                systemFields: archiver.encodedData,
                plain: fields.plain,
                encrypted: fields.encrypted
            )
        }

        static func mapError(_ error: Error) -> MemoryCloudError {
            guard let ckError = error as? CKError else {
                return .other(error.localizedDescription)
            }
            if ckError.code == .serverRecordChanged, let serverRecord = ckError.serverRecord {
                if let decoded = try? fromCKRecord(serverRecord) { return .serverRecordChanged(serverRecord: decoded) }
                return .other("Could not read the server's asset during conflict recovery")
            }
            if ckError.code == .unknownItem {
                return .notFound
            }
            switch ckError.code {
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
                return .networkFailure(ckError.localizedDescription)
            default:
                return .other(ckError.localizedDescription)
            }
        }
    }
#endif
