import Foundation
import ZweiDomain

/// An ``AuditLog`` that keeps records on this device and syncs them through the iCloud private database.
///
/// - Every record is appended locally first, then pushed as a content-free `AuditRecord` in CloudKit.
/// - A failed push (offline, no iCloud account) is kept and retried on the next append, read or ``refresh()``.
/// - ``records()`` and ``refresh()`` pull other devices' audit records into the local log without duplicates and return
///   all records oldest first.
public actor SyncedAuditLog: AuditLog {
    private let local: any AuditLog
    private let cloud: any CloudDatabase
    private var token: CloudChangeToken?
    private var known: Set<CloudRecordID> = []
    private var pendingSaves: [CloudRecordID: CloudRecord] = [:]
    private var seededLocal = false

    public init(local: any AuditLog, cloud: any CloudDatabase) {
        self.local = local
        self.cloud = cloud
    }

    /// Whether some local audit records have not reached the cloud yet.
    public var hasPendingChanges: Bool { !pendingSaves.isEmpty }

    // MARK: AuditLog

    public func append(_ record: AuditRecord) async throws {
        try await local.append(record)
        let cloudRecord = AuditRecords.cloudRecord(for: record)
        pendingSaves[cloudRecord.id] = cloudRecord
        await flush()
    }

    public func records() async throws -> [AuditRecord] {
        await refresh()
        return try await local.records().sorted { ($0.time, $0.id.uuidString) < ($1.time, $1.id.uuidString) }
    }

    // MARK: Sync

    /// Pushes pending local records and pulls other devices' audit records into the local log.
    public func refresh() async {
        await flush()
        do {
            try await pull()
            if !seededLocal {
                seededLocal = true
                let localRecords = (try? await local.records()) ?? []
                for record in localRecords {
                    let cloudRecord = AuditRecords.cloudRecord(for: record)
                    if !known.contains(cloudRecord.id), pendingSaves[cloudRecord.id] == nil {
                        pendingSaves[cloudRecord.id] = cloudRecord
                    }
                }
                await flush()
            }
        } catch {
            // Offline or no iCloud account; retried on the next refresh.
        }
    }

    private func flush() async {
        guard hasPendingChanges else { return }
        let saving = Array(pendingSaves.values)
        do {
            try await cloud.modify(saving: saving, deleting: [])
        } catch {
            return
        }
        for record in saving where pendingSaves[record.id] == record {
            known.insert(record.id)
            pendingSaves[record.id] = nil
        }
    }

    private func pull() async throws {
        let changes = try await cloud.changes(since: token)
        var localIDs = Set((try await local.records()).map(\.id))
        for record in changes.saved where record.id.type == AuditRecords.recordType {
            known.insert(record.id)
            guard let audit = AuditRecords.auditRecord(from: record), !localIDs.contains(audit.id) else { continue }
            try await local.append(audit)
            localIDs.insert(audit.id)
        }
        token = changes.token
    }
}
