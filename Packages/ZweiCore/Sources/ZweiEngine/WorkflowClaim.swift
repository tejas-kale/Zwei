import Foundation
import ZweiDomain
import ZweiMemory
import ZweiSource

/// A Workflow's CloudKit claim record `{ due time, holder, expiresAt, attempts, nextRetryAt }` (§5.9), separate from
/// the Writer's lease. Whoever holds it runs the Run for `dueAt`; it is held for 5 minutes and renewed each minute,
/// so a Run that dies frees it for any device. `finished` marks the due time done (posted, quiet, or given up).
public struct WorkflowClaim: Hashable, Sendable {
    public static let defaultDuration: TimeInterval = 5 * 60
    public static let defaultRenewalInterval: Duration = .seconds(60)

    public var workflowID: String
    public var dueAt: Date
    public var holder: DeviceID
    public var expiresAt: Date
    /// Runs started for `dueAt`, the one in progress included.
    public var attempts: Int
    /// No device may retry before this.
    public var nextRetryAt: Date?
    public var finished: Bool
    public var missed: Bool
    /// The due time settled before this one, if any: a late Run covers every Schedule time after it (§5.11).
    public var previousDueAt: Date?
    public var watchState: WatchState?
    public var watchPending: WatchPending?
    /// A content-free classifier category used to distinguish repeated rate limits from other failures.
    public var lastFailureKind: String?
    public var changeTag: String?
    public var systemFields: Data?

    public init(
        workflowID: String, dueAt: Date, holder: DeviceID, expiresAt: Date, attempts: Int, nextRetryAt: Date? = nil,
        finished: Bool = false, missed: Bool = false, previousDueAt: Date? = nil, watchState: WatchState? = nil, watchPending: WatchPending? = nil, lastFailureKind: String? = nil, changeTag: String? = nil, systemFields: Data? = nil
    ) {
        self.workflowID = workflowID
        self.dueAt = dueAt
        self.holder = holder
        self.expiresAt = expiresAt
        self.attempts = attempts
        self.nextRetryAt = nextRetryAt
        self.finished = finished
        self.missed = missed
        self.previousDueAt = previousDueAt
        self.watchState = watchState
        self.watchPending = watchPending
        self.lastFailureKind = lastFailureKind
        self.changeTag = changeTag
        self.systemFields = systemFields
    }
}

/// How failed Runs back off: about an hour in all, then the device whose Run fails last posts the failure notice.
public struct WorkflowRetryPolicy: Hashable, Sendable {
    /// The wait after each failed attempt, in seconds.
    public var delays: [TimeInterval]

    public init(delays: [TimeInterval] = [1, 2, 4, 8, 15, 30].map { $0 * 60 }) {
        self.delays = delays
    }

    /// Attempts allowed for one due time: the first Run plus one per delay.
    public var maxAttempts: Int { delays.count + 1 }
}

/// Takes, renews and settles Workflow claims through CloudKit with `.ifServerRecordUnchanged`.
public struct WorkflowClaimManager: Sendable {
    public static let recordType = "WorkflowClaim"
    public let cloud: any MemoryCloudDatabase

    public init(cloud: any MemoryCloudDatabase) {
        self.cloud = cloud
    }

    public enum ClaimResult: Hashable, Sendable {
        case claimed(WorkflowClaim)
        /// Another Run (on any device) holds an unexpired claim.
        case heldByOther(DeviceID)
        /// An earlier attempt failed; nobody retries before this.
        case waitingForRetry(until: Date)
        /// This due time is already settled, or a later one has been claimed.
        case alreadyDone
    }

    public enum FailureResult: Hashable, Sendable {
        case willRetry(at: Date)
        /// That was the last attempt: the caller posts the failure notice.
        case gaveUp
    }

    public static func recordID(for workflowID: String) -> String { "workflow-claim-\(workflowID)" }

    public func fetch(workflowID: String) async throws -> WorkflowClaim? {
        try await cloud.fetch(recordType: Self.recordType, id: Self.recordID(for: workflowID))
            .flatMap { Self.decode($0, workflowID: workflowID) }
    }

    /// Claims the Run for `due`, if nobody holds it, it is not waiting to retry and it is not settled.
    public func tryClaim(
        workflowID: String, due: Date, by device: DeviceID, now: Date,
        duration: TimeInterval = WorkflowClaim.defaultDuration, preserveUnfinished: Bool = false
    ) async throws -> ClaimResult {
        let existing = try await fetch(workflowID: workflowID)
        var desired: WorkflowClaim
        if let existing, existing.dueAt == due || (preserveUnfinished && !existing.finished) {
            if existing.finished { return .alreadyDone }
            if existing.expiresAt > now { return .heldByOther(existing.holder) }
            if let retryAt = existing.nextRetryAt, retryAt > now { return .waitingForRetry(until: retryAt) }
            desired = existing
            desired.attempts += 1
        } else if let existing, !existing.finished, existing.expiresAt > now {
            return .heldByOther(existing.holder)
        } else if let existing, existing.dueAt > due {
            return .alreadyDone
        } else {
            desired = WorkflowClaim(
                workflowID: workflowID, dueAt: due, holder: device, expiresAt: now, attempts: 1,
                previousDueAt: existing?.dueAt, watchState: existing?.watchState, watchPending: existing?.watchPending, changeTag: existing?.changeTag, systemFields: existing?.systemFields)
        }
        desired.holder = device
        desired.expiresAt = now.addingTimeInterval(duration)
        desired.nextRetryAt = nil
        do {
            let saved = try await cloud.saveIfUnchanged(Self.encode(desired))
            return .claimed(Self.decode(saved, workflowID: workflowID) ?? desired)
        } catch MemoryCloudError.serverRecordChanged(let server) {
            let holder = server.plain["holder"]?.string.map(DeviceID.init) ?? DeviceID("other-device")
            return .heldByOther(holder)
        }
    }

    /// Extends the claim while its Run goes on.
    public func renew(
        _ claim: WorkflowClaim, now: Date, duration: TimeInterval = WorkflowClaim.defaultDuration
    ) async throws -> WorkflowClaim {
        var updated = claim
        updated.expiresAt = now.addingTimeInterval(duration)
        let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
        return Self.decode(saved, workflowID: claim.workflowID) ?? updated
    }

    /// Saves a poll batch under the claim before its Run, without advancing completed progress.
    public func stageWatch(_ claim: WorkflowClaim, pending: WatchPending) async throws -> WorkflowClaim {
        var updated = claim
        updated.watchPending = pending
        let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
        return Self.decode(saved, workflowID: claim.workflowID) ?? updated
    }

    /// Settles the due time: the Run posted, ended quiet, or gave up after its notice.
    public func finish(_ claim: WorkflowClaim, now: Date, watchState: WatchState? = nil, missed: Bool = false) async throws {
        var updated = claim
        updated.finished = true
        updated.missed = missed
        if let watchState { updated.watchState = watchState; updated.watchPending = nil }
        updated.expiresAt = now
        updated.nextRetryAt = nil
        _ = try await cloud.saveIfUnchanged(Self.encode(updated))
    }

    /// Records a failed attempt and frees the claim: either a retry after the policy's next delay, or, after the last
    /// attempt, the end of retrying (the claim is then finished).
    public func fail(_ claim: WorkflowClaim, now: Date, policy: WorkflowRetryPolicy, failureKind: String? = nil) async throws -> FailureResult {
        var updated = claim
        updated.expiresAt = now
        updated.lastFailureKind = failureKind
        let result: FailureResult
        if claim.attempts >= policy.maxAttempts {
            updated.finished = true
            updated.nextRetryAt = nil
            result = .gaveUp
        } else {
            let retryAt = now.addingTimeInterval(policy.delays[max(0, claim.attempts - 1)])
            updated.nextRetryAt = retryAt
            result = .willRetry(at: retryAt)
        }
        _ = try await cloud.saveIfUnchanged(Self.encode(updated))
        return result
    }

    // MARK: Record encoding (plain fields only: no content)

    static func encode(_ claim: WorkflowClaim) -> MemoryCloudRecord {
        var plain: [String: CloudValue] = [
            "dueAt": .date(claim.dueAt),
            "holder": .string(claim.holder.rawValue),
            "expiresAt": .date(claim.expiresAt),
            "attempts": .int(claim.attempts),
            "finished": .int(claim.finished ? 1 : 0),
            "missed": .int(claim.missed ? 1 : 0),
        ]
        if let kind = claim.lastFailureKind { plain["lastFailureKind"] = .string(kind) }
        if let nextRetryAt = claim.nextRetryAt { plain["nextRetryAt"] = .date(nextRetryAt) }
        if let previousDueAt = claim.previousDueAt { plain["previousDueAt"] = .date(previousDueAt) }
        let state = claim.watchState.flatMap { try? JSONEncoder().encode($0) }
        let pending = claim.watchPending.flatMap { try? JSONEncoder().encode($0) }
        var encrypted: [String: CloudValue] = [:]
        if let state { encrypted["watchState"] = .encryptedBytes(state) }
        if let pending { encrypted["watchPending"] = .encryptedBytes(pending) }
        return MemoryCloudRecord(
            recordType: recordType, id: recordID(for: claim.workflowID), changeTag: claim.changeTag,
            systemFields: claim.systemFields, plain: plain,
            encrypted: encrypted,
            removedPlainFields: Set([
                claim.nextRetryAt == nil ? "nextRetryAt" : nil,
                claim.previousDueAt == nil ? "previousDueAt" : nil,
                claim.lastFailureKind == nil ? "lastFailureKind" : nil,
            ].compactMap { $0 }),
            removedEncryptedFields: Set([
                claim.watchState == nil ? "watchState" : nil,
                claim.watchPending == nil ? "watchPending" : nil,
            ].compactMap { $0 }))
    }

    static func decode(_ record: MemoryCloudRecord, workflowID: String) -> WorkflowClaim? {
        guard record.recordType == recordType,
            let dueAt = record.plain["dueAt"]?.date,
            let holder = record.plain["holder"]?.string,
            let expiresAt = record.plain["expiresAt"]?.date
        else { return nil }
        return WorkflowClaim(
            workflowID: workflowID, dueAt: dueAt, holder: DeviceID(holder), expiresAt: expiresAt,
            attempts: record.plain["attempts"]?.int ?? 0, nextRetryAt: record.plain["nextRetryAt"]?.date,
            finished: (record.plain["finished"]?.int ?? 0) != 0, missed: (record.plain["missed"]?.int ?? 0) != 0, previousDueAt: record.plain["previousDueAt"]?.date,
            watchState: record.encrypted["watchState"]?.data.flatMap { try? JSONDecoder().decode(WatchState.self, from: $0) },
            watchPending: record.encrypted["watchPending"]?.data.flatMap { try? JSONDecoder().decode(WatchPending.self, from: $0) },
            lastFailureKind: record.plain["lastFailureKind"]?.string,
            changeTag: record.changeTag,
            systemFields: record.systemFields)
    }
}
