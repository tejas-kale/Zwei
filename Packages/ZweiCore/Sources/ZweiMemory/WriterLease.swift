import Foundation
import ZweiDomain
import ZweiSource

/// The CloudKit lease record `{ holder, expiresAt, cursor }` governing which device runs the Writer.
///
/// Taken with `.ifServerRecordUnchanged`, held for 5 minutes and renewed each minute. The cursor is the last Source
/// entry processed, so a run that dies mid-flight loses nothing and the next device picks up cleanly once the lease
/// expires.
public struct WriterLease: Hashable, Sendable {
    /// Default lease duration: 5 minutes.
    public static let defaultDuration: TimeInterval = 5 * 60
    /// Default lease renewal cadence: every 1 minute.
    public static let defaultRenewalInterval: Duration = .seconds(60)

    public var holder: DeviceID
    public var expiresAt: Date
    public var cursor: EntryID?
    public var changeTag: String?
    public var systemFields: Data?

    public init(
        holder: DeviceID,
        expiresAt: Date,
        cursor: EntryID? = nil,
        changeTag: String? = nil,
        systemFields: Data? = nil
    ) {
        self.holder = holder
        self.expiresAt = expiresAt
        self.cursor = cursor
        self.changeTag = changeTag
        self.systemFields = systemFields
    }

    public func isExpired(at now: Date) -> Bool {
        expiresAt <= now
    }
}

/// Manages acquiring, renewing, committing and releasing the Writer's CloudKit lease record.
public struct WriterLeaseManager: Sendable {
    public let cloud: any MemoryCloudDatabase

    public init(cloud: any MemoryCloudDatabase) {
        self.cloud = cloud
    }

    /// Reads the current lease record from CloudKit, if one exists.
    public func fetch() async throws -> WriterLease? {
        guard let record = try await cloud.fetch(
            recordType: MemoryCloudSchema.leaseRecordType,
            id: MemoryCloudSchema.leaseRecordName
        ) else {
            return nil
        }
        return Self.decode(record)
    }

    /// Attempts to acquire the lease for `holder` using `.ifServerRecordUnchanged`.
    ///
    /// Returns the acquired lease (preserving the existing `cursor`), or `nil` when another device holds an unexpired
    /// lease or wins a simultaneous save race.
    public func tryAcquire(
        holder: DeviceID,
        now: Date,
        duration: TimeInterval = WriterLease.defaultDuration
    ) async throws -> WriterLease? {
        let existing = try await fetch()
        if let existing, existing.holder != holder, !existing.isExpired(at: now) {
            return nil
        }

        let desired = WriterLease(
            holder: holder,
            expiresAt: now.addingTimeInterval(duration),
            cursor: existing?.cursor,
            changeTag: existing?.changeTag,
            systemFields: existing?.systemFields
        )
        do {
            let saved = try await cloud.saveIfUnchanged(Self.encode(desired))
            return Self.decode(saved)
        } catch MemoryCloudError.serverRecordChanged {
            return nil
        }
    }

    /// Extends `lease`'s expiry by `duration` using `.ifServerRecordUnchanged`, leaving `cursor` untouched.
    public func renew(
        _ lease: WriterLease,
        now: Date,
        duration: TimeInterval = WriterLease.defaultDuration
    ) async throws -> WriterLease {
        var updated = lease
        updated.expiresAt = now.addingTimeInterval(duration)
        let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
        guard let decoded = Self.decode(saved) else {
            throw MemoryCloudError.other("Could not decode renewed Writer lease.")
        }
        return decoded
    }

    /// Advances `cursor` to `newCursor` and releases the lease (`expiresAt = now`) atomically via
    /// `.ifServerRecordUnchanged`.
    public func commitAndRelease(
        _ lease: WriterLease,
        cursor newCursor: EntryID?,
        now: Date
    ) async throws -> WriterLease {
        var updated = lease
        updated.cursor = newCursor
        updated.expiresAt = now
        let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
        guard let decoded = Self.decode(saved) else {
            throw MemoryCloudError.other("Could not decode committed Writer lease.")
        }
        return decoded
    }

    /// Releases the lease (`expiresAt = now`) without moving `cursor`. Used on failure or when there is nothing new to
    /// process.
    public func releaseWithoutAdvancingCursor(_ lease: WriterLease, now: Date) async throws {
        var updated = lease
        updated.expiresAt = now
        _ = try await cloud.saveIfUnchanged(Self.encode(updated))
    }

    // MARK: Record encoding

    static func encode(_ lease: WriterLease) -> MemoryCloudRecord {
        var plain: [String: CloudValue] = [
            "holder": .string(lease.holder.rawValue),
            "expiresAt": .date(lease.expiresAt),
        ]
        if let cursor = lease.cursor {
            plain["cursor"] = .string(cursor.description)
        }
        return MemoryCloudRecord(
            recordType: MemoryCloudSchema.leaseRecordType,
            id: MemoryCloudSchema.leaseRecordName,
            changeTag: lease.changeTag,
            systemFields: lease.systemFields,
            plain: plain,
            encrypted: [:]
        )
    }

    static func decode(_ record: MemoryCloudRecord) -> WriterLease? {
        guard record.recordType == MemoryCloudSchema.leaseRecordType,
            let holderRaw = record.plain["holder"]?.string,
            let expiresAt = record.plain["expiresAt"]?.date
        else { return nil }
        let cursor = record.plain["cursor"]?.string
            .flatMap(UUID.init(uuidString:))
            .map(EntryID.init)
        return WriterLease(
            holder: DeviceID(holderRaw),
            expiresAt: expiresAt,
            cursor: cursor,
            changeTag: record.changeTag,
            systemFields: record.systemFields
        )
    }
}
