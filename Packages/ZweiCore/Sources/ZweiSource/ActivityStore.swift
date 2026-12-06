import Foundation
import SQLite3
import Synchronization
import ZweiDomain

struct ActivityContribution: Codable, Sendable {
    let id: UUID
    let month: YearMonth
    let bucket: ModelBucket?
    let input: Int
    let output: Int
    let cached: Int
    let cost: Double
    let origin: String?
    let sequence: Int?

    init(compacting value: ActivityContribution) {
        id = value.id
        month = value.month
        bucket = value.bucket
        input = 0
        output = 0
        cached = 0
        cost = 0
        origin = value.origin
        sequence = value.sequence
    }

    init(call: ActivityCall, calendar: Calendar, sequence: Int? = nil, month: YearMonth? = nil) {
        id = call.id
        self.month = month ?? YearMonth.from(call.startedAt, calendar: calendar)
        bucket = call.modelBucket
        input = call.inputTokens ?? 0
        output = call.outputTokens ?? 0
        cached = call.cachedTokens ?? 0
        cost = call.estimatedCostUSD
        origin = call.device.rawValue
        self.sequence = sequence
    }
}

struct ActivitySnapshot: Codable, Sendable {
    let origin: String
    let month: YearMonth
    let bucket: ModelBucket
    let sequence: Int
    let count: Int
    let input: Int
    let output: Int
    let cached: Int
    let cost: Double
}

/// Activity on this device: every Gemini and connector Call (no content), kept for 90 days, plus monthly per-Brain
/// totals kept forever.
///
/// Lives in its own tables (`activity_calls`, `monthly_brain_totals`, `activity_local`) in the per-device Zwei SQLite
/// file (or in memory for tests). Separate from `source_entries`, so Forget leaves Activity completely untouched.
public final class ActivityStore: Sendable {
    /// Default retention window for individual Call rows (90 days). Monthly per-Brain totals are kept forever.
    public static let retentionDays = 90

    /// The SQLite file, or `nil` when Activity lives in memory (tests, previews).
    public let url: URL?
    /// This device, recorded on Calls it writes.
    public let device: DeviceID

    private let clock: @Sendable () -> Date
    private let calendar: Calendar
    private let state: Mutex<State>

    private struct State {
        var db: Connection?
        var subscribers: [UUID: AsyncStream<ActivityCall>.Continuation] = [:]

        func open() throws -> Connection {
            guard let db else { throw SourceStore.Failure.closed }
            return db
        }
    }

    public static func open(
        at url: URL?,
        device: DeviceID,
        clock: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current
    ) throws -> ActivityStore {
        let db = try Connection(path: url?.path(percentEncoded: false) ?? ":memory:")
        try db.execute(Self.schema)
        return ActivityStore(url: url, device: device, clock: clock, calendar: calendar, db: db)
    }

    private init(
        url: URL?, device: DeviceID, clock: @escaping @Sendable () -> Date, calendar: Calendar, db: Connection
    ) {
        self.url = url
        self.device = device
        self.clock = clock
        self.calendar = calendar
        state = Mutex(State(db: db))
    }

    public func close() {
        let subscribers = state.withLock { state in
            state.db = nil
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }

    // MARK: Writing

    /// Records a local Call and updates monthly per-Brain totals. Returns `false` if a Call with the same ID already
    /// exists (idempotent).
    @discardableResult
    public func record(_ call: ActivityCall) throws -> Bool {
        try insert(call)
    }

    /// Inserts a Call (local or synced from another device). Idempotent by `call.id`, so syncing never double-counts
    /// monthly totals.
    @discardableResult
    public func insert(_ call: ActivityCall) throws -> Bool {
        try insert(call, sequence: nil, month: nil)
    }

    func insert(_ call: ActivityCall, sequence: Int?, month: YearMonth?) throws -> Bool {
        let millis = SourceStore.millis(call.startedAt)
        let monthKey = (month ?? YearMonth.from(call.startedAt, calendar: calendar)).key
        let body = try JSONEncoder().encode(call)
        let subscribers = try state.withLock { state -> [AsyncStream<ActivityCall>.Continuation]? in
            let db = try state.open()
            let exists = try db.query("SELECT 1 FROM activity_calls WHERE id = ? UNION ALL SELECT 1 FROM activity_expired_calls WHERE id = ?", [.text(call.id.uuidString), .text(call.id.uuidString)]) {
                _ in true
            }
            guard exists.isEmpty else { return nil }

            try db.run("BEGIN IMMEDIATE", [])
            do {
                try db.run(
                    """
                    INSERT INTO activity_calls (id, started_ms, month_key, device, body)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    [
                        .text(call.id.uuidString),
                        .int(millis),
                        .text(monthKey),
                        .text(call.device.rawValue),
                        .blob(body),
                    ])

                let localSequence: Int?
                if call.device == device {
                    localSequence = try db.query("SELECT COALESCE(MAX(sequence), 0) + 1 FROM activity_call_accounting WHERE origin = ?", [.text(device.rawValue)]) { Int($0.int64(0)) }.first ?? 1
                } else {
                    localSequence = sequence
                }
                let contribution = ActivityContribution(call: call, calendar: calendar, sequence: localSequence, month: month)
                try db.run("INSERT INTO activity_call_accounting (id, origin, sequence, body) VALUES (?, ?, ?, ?)",
                    [.text(call.id.uuidString), .text(call.device.rawValue), localSequence.map { .int(Int64($0)) } ?? .null, .blob(try JSONEncoder().encode(contribution))])
                let covered = try Self.coverage(origin: call.device.rawValue, month: contribution.month,
                                                bucket: contribution.bucket, db: db)
                if localSequence == nil || localSequence! > covered {
                    try Self.addTotal(contribution, db: db)
                }
                try db.run("COMMIT", [])
            } catch { try? db.run("ROLLBACK", []); throw error }
            return Array(state.subscribers.values)
        }
        guard let subscribers else { return false }
        for subscriber in subscribers { subscriber.yield(call) }
        return true
    }

    private static func addTotal(_ contribution: ActivityContribution, db: Connection) throws {
        guard let bucket = contribution.bucket else { return }
        let existing = try db.query(
            "SELECT call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd FROM monthly_brain_totals WHERE month = ? AND bucket = ?",
            [.text(contribution.month.key), .text(bucket.rawValue)]
        ) { row in (Int(row.int64(0)), Int(row.int64(1)), Int(row.int64(2)), Int(row.int64(3)), Self.double(from: row.text(4))) }.first
        try db.run("""
            INSERT INTO monthly_brain_totals (month, bucket, call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd)
            VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(month, bucket) DO UPDATE SET
            call_count = excluded.call_count, input_tokens = excluded.input_tokens, output_tokens = excluded.output_tokens,
            cached_tokens = excluded.cached_tokens, estimated_cost_usd = excluded.estimated_cost_usd
            """, [.text(contribution.month.key), .text(bucket.rawValue), .int(Int64((existing?.0 ?? 0) + 1)),
                  .int(Int64((existing?.1 ?? 0) + contribution.input)), .int(Int64((existing?.2 ?? 0) + contribution.output)),
                  .int(Int64((existing?.3 ?? 0) + contribution.cached)), .text(String((existing?.4 ?? 0) + contribution.cost))])
    }

    private static func coverage(origin: String, month: YearMonth, bucket: ModelBucket?, db: Connection) throws -> Int {
        guard let bucket else { return 0 }
        return try db.query("SELECT sequence FROM activity_month_snapshots WHERE origin = ? AND month = ? AND bucket = ?",
                            [.text(origin), .text(month.key), .text(bucket.rawValue)]) { Int($0.int64(0)) }.first ?? 0
    }

    func contribution(for id: UUID) throws -> ActivityContribution? {
        let body = try state.withLock { state in
            try state.open().query("SELECT body FROM activity_call_accounting WHERE id = ?", [.text(id.uuidString)]) { $0.blob(0) ?? Data() }.first
        }
        return try body.map { try JSONDecoder().decode(ActivityContribution.self, from: $0) }
    }

    func snapshotsForLocalCalls() throws -> [ActivitySnapshot] {
        try state.withLock { state in
            let db = try state.open()
            let bodies = try db.query("SELECT body FROM activity_call_accounting WHERE origin = ? AND sequence IS NOT NULL", [.text(device.rawValue)]) { $0.blob(0) ?? Data() }
            let contributions = try bodies.map { try JSONDecoder().decode(ActivityContribution.self, from: $0) }
            let snapshotBodies = try db.query("SELECT body FROM activity_month_snapshots WHERE origin = ?", [.text(device.rawValue)]) { $0.blob(0) ?? Data() }
            let previous = try snapshotBodies.map { try JSONDecoder().decode(ActivitySnapshot.self, from: $0) }
            let grouped = Dictionary(grouping: contributions.filter { $0.bucket != nil }) { "\($0.month.key)/\($0.bucket!.rawValue)" }
            return grouped.values.compactMap { calls in
                guard let first = calls.first, let bucket = first.bucket else { return nil }
                let base = previous.first { $0.month == first.month && $0.bucket == bucket }
                let newer = calls.filter { ($0.sequence ?? 0) > (base?.sequence ?? 0) }
                return ActivitySnapshot(origin: device.rawValue, month: first.month, bucket: bucket,
                    sequence: max(base?.sequence ?? 0, newer.compactMap(\.sequence).max() ?? 0),
                    count: (base?.count ?? 0) + newer.count,
                    input: (base?.input ?? 0) + newer.reduce(0) { $0 + $1.input },
                    output: (base?.output ?? 0) + newer.reduce(0) { $0 + $1.output },
                    cached: (base?.cached ?? 0) + newer.reduce(0) { $0 + $1.cached },
                    cost: (base?.cost ?? 0) + newer.reduce(0) { $0 + $1.cost })
            }
        }
    }

    func applySnapshot(_ snapshot: ActivitySnapshot) throws {
        try state.withLock { state in
            let db = try state.open()
            let args: [Connection.Value] = [.text(snapshot.origin), .text(snapshot.month.key), .text(snapshot.bucket.rawValue)]
            let old = try db.query("SELECT body FROM activity_month_snapshots WHERE origin = ? AND month = ? AND bucket = ?", args) { $0.blob(0) ?? Data() }.first.flatMap { try? JSONDecoder().decode(ActivitySnapshot.self, from: $0) }
            guard snapshot.sequence > (old?.sequence ?? 0) else { return }
            let bodies = try db.query("SELECT body FROM activity_call_accounting WHERE origin = ? AND sequence > ? AND sequence <= ?", [.text(snapshot.origin), .int(Int64(old?.sequence ?? 0)), .int(Int64(snapshot.sequence))]) { $0.blob(0) ?? Data() }
            let overlap = try bodies.map { try JSONDecoder().decode(ActivityContribution.self, from: $0) }.filter { $0.month == snapshot.month && $0.bucket == snapshot.bucket }
            let current = try db.query("SELECT call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd FROM monthly_brain_totals WHERE month = ? AND bucket = ?", [.text(snapshot.month.key), .text(snapshot.bucket.rawValue)]) { (Int($0.int64(0)), Int($0.int64(1)), Int($0.int64(2)), Int($0.int64(3)), Self.double(from: $0.text(4))) }.first
            let count = (current?.0 ?? 0) + snapshot.count - (old?.count ?? 0) - overlap.count
            let input = (current?.1 ?? 0) + snapshot.input - (old?.input ?? 0) - overlap.reduce(0) { $0 + $1.input }
            let output = (current?.2 ?? 0) + snapshot.output - (old?.output ?? 0) - overlap.reduce(0) { $0 + $1.output }
            let cached = (current?.3 ?? 0) + snapshot.cached - (old?.cached ?? 0) - overlap.reduce(0) { $0 + $1.cached }
            let cost = (current?.4 ?? 0) + snapshot.cost - (old?.cost ?? 0) - overlap.reduce(0) { $0 + $1.cost }
            try db.run("BEGIN IMMEDIATE", [])
            do {
                try db.run("INSERT INTO monthly_brain_totals (month, bucket, call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(month, bucket) DO UPDATE SET call_count=excluded.call_count, input_tokens=excluded.input_tokens, output_tokens=excluded.output_tokens, cached_tokens=excluded.cached_tokens, estimated_cost_usd=excluded.estimated_cost_usd", [.text(snapshot.month.key), .text(snapshot.bucket.rawValue), .int(Int64(count)), .int(Int64(input)), .int(Int64(output)), .int(Int64(cached)), .text(String(cost))])
                try db.run("INSERT INTO activity_month_snapshots (origin, month, bucket, sequence, body) VALUES (?, ?, ?, ?, ?) ON CONFLICT(origin, month, bucket) DO UPDATE SET sequence=excluded.sequence, body=excluded.body", args + [.int(Int64(snapshot.sequence)), .blob(try JSONEncoder().encode(snapshot))])
                try db.run("COMMIT", [])
            } catch { try? db.run("ROLLBACK", []); throw error }
        }
    }

    func confirmedSnapshot(_ snapshot: ActivitySnapshot, name: String) throws {
        try applySnapshot(snapshot)
        try state.withLock { state in
            let db = try state.open()
            try db.run("INSERT OR IGNORE INTO activity_snapshot_uploads (name, origin, month, bucket, sequence) VALUES (?, ?, ?, ?, ?)", [.text(name), .text(snapshot.origin), .text(snapshot.month.key), .text(snapshot.bucket.rawValue), .int(Int64(snapshot.sequence))])
            let accounted = try db.query("SELECT id, body FROM activity_call_accounting WHERE origin = ? AND sequence <= ?", [.text(snapshot.origin), .int(Int64(snapshot.sequence))]) { ($0.text(0) ?? "", $0.blob(1) ?? Data()) }
            for (id, body) in accounted {
                guard let contribution = try? JSONDecoder().decode(ActivityContribution.self, from: body),
                      contribution.month == snapshot.month, contribution.bucket == snapshot.bucket else { continue }
                let compact = try JSONEncoder().encode(ActivityContribution(compacting: contribution))
                try db.run("UPDATE activity_call_accounting SET body = ? WHERE id = ?", [.blob(compact), .text(id)])
                try db.run("UPDATE activity_expired_calls SET body = ? WHERE id = ?", [.blob(compact), .text(id)])
            }
            let rows = try db.query("SELECT id, body FROM activity_expired_calls WHERE uploaded = 0", []) { ($0.text(0) ?? "", $0.blob(1) ?? Data()) }
            for (id, body) in rows {
                guard let contribution = try? JSONDecoder().decode(ActivityContribution.self, from: body),
                      contribution.origin == snapshot.origin, contribution.month == snapshot.month,
                      contribution.bucket == snapshot.bucket, let sequence = contribution.sequence,
                      sequence <= snapshot.sequence else { continue }
                try db.run("UPDATE activity_expired_calls SET uploaded = 1 WHERE id = ?", [.text(id)])
            }
        }
    }

    func resetUploadedSnapshots() throws {
        try state.withLock { state in try state.open().run("DELETE FROM activity_snapshot_uploads", []) }
    }

    func uploadedSnapshotNames() throws -> Set<String> {
        try state.withLock { state in
            Set(try state.open().query("SELECT name FROM activity_snapshot_uploads", []) { $0.text(0) ?? "" })
        }
    }

    func obsoleteSnapshotNames() throws -> [String] {
        try state.withLock { state in
            try state.open().query("SELECT a.name FROM activity_snapshot_uploads a WHERE EXISTS (SELECT 1 FROM activity_snapshot_uploads b WHERE a.origin = b.origin AND a.month = b.month AND a.bucket = b.bucket AND b.sequence > a.sequence)", []) { $0.text(0) ?? "" }
        }
    }

    func forgetSnapshotName(_ name: String) throws {
        try state.withLock { state in try state.open().run("DELETE FROM activity_snapshot_uploads WHERE name = ?", [.text(name)]) }
    }

    func expiredCallIDs() throws -> [UUID] {
        try state.withLock { state in
            try state.open().query("SELECT id FROM activity_expired_calls WHERE uploaded = 1 AND deleted = 0", []) { UUID(uuidString: $0.text(0) ?? "") }.compactMap { $0 }
        }
    }

    func markCloudCallDeleted(_ id: UUID) throws {
        try state.withLock { state in
            try state.open().run("UPDATE activity_expired_calls SET deleted = 1 WHERE id = ?", [.text(id.uuidString)])
        }
    }

    // MARK: Reading

    public func call(_ id: UUID) throws -> ActivityCall? {
        try read("SELECT body FROM activity_calls WHERE id = ?", [.text(id.uuidString)]).first
    }

    /// Calls matching `filter`, newest first, up to `limit`.
    public func calls(matching filter: ActivityFilter = ActivityFilter(), limit: Int = 200) throws -> [ActivityCall] {
        let all = try read("SELECT body FROM activity_calls ORDER BY started_ms DESC, id DESC", [])
        if filter.isEmpty {
            return Array(all.prefix(limit))
        }
        return Array(all.filter { filter.matches($0) }.prefix(limit))
    }

    /// Calls that started strictly after `date`, newest first.
    public func calls(startingAfter date: Date) throws -> [ActivityCall] {
        try read("SELECT body FROM activity_calls WHERE started_ms >= ? ORDER BY started_ms DESC, id DESC",
                 [.int(SourceStore.millis(date))]).filter { $0.startedAt > date }
    }

    /// Calls recorded for a specific Chat Turn, oldest first (for "show calls" in the Brain pop-up).
    public func calls(forTurn turnID: EntryID) throws -> [ActivityCall] {
        let all = try read("SELECT body FROM activity_calls ORDER BY started_ms ASC, id ASC", [])
        return all.filter { $0.reference?.turnID == turnID }
    }

    /// Calls recorded for a specific Workflow Run, oldest first (for "show calls" in a Run's Post).
    public func calls(forRun runID: String) throws -> [ActivityCall] {
        let all = try read("SELECT body FROM activity_calls ORDER BY started_ms ASC, id ASC", [])
        return all.filter { $0.reference?.runID == runID }
    }

    /// All Calls recorded in `month`, oldest first.
    public func calls(in month: YearMonth) throws -> [ActivityCall] {
        try read(
            "SELECT body FROM activity_calls WHERE month_key = ? ORDER BY started_ms ASC, id ASC",
            [.text(month.key)])
    }

    /// All Calls written by `device`, oldest first (used by ``ActivitySync`` to enqueue pending uploads).
    public func calls(by device: DeviceID) throws -> [ActivityCall] {
        try read(
            "SELECT body FROM activity_calls WHERE device = ? ORDER BY started_ms ASC, id ASC",
            [.text(device.rawValue)])
    }

    /// All monthly per-Brain totals, newest month first. Kept forever even after Calls are pruned at 90 days.
    public func monthlyTotals() throws -> [MonthlyBrainTotal] {
        try state.withLock { state in
            try state.open().query(
                """
                SELECT month, bucket, call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd
                FROM monthly_brain_totals
                ORDER BY month DESC, bucket ASC
                """, []
            ) { row in
                guard let month = YearMonth(key: row.text(0) ?? ""),
                    let bucket = ModelBucket(rawValue: row.text(1) ?? "")
                else { return nil }
                return MonthlyBrainTotal(
                    month: month,
                    bucket: bucket,
                    callCount: Int(row.int64(2)),
                    inputTokens: Int(row.int64(3)),
                    outputTokens: Int(row.int64(4)),
                    cachedTokens: Int(row.int64(5)),
                    estimatedCostUSD: Self.double(from: row.text(6))
                )
            }.compactMap { $0 }
        }
    }

    /// Monthly per-Brain totals for one `month`.
    public func monthlyTotals(for month: YearMonth) throws -> [MonthlyBrainTotal] {
        try monthlyTotals().filter { $0.month == month }
    }

    /// Computes estimated Spend for `month` against `budgetUSD`, split by category (Chat, Workflows, Writer, Routing)
    /// and by Brain. Permanent monthly totals preserve overall and Brain figures after Calls are pruned; category
    /// figures describe the retained Calls.
    public func spendSummary(for month: YearMonth, budgetUSD: Double?) throws -> SpendSummary {
        let monthCalls = try calls(in: month)
        var byCategory: [SpendCategory: Double] = [:]
        for category in SpendCategory.allCases { byCategory[category] = 0 }
        var byBrain: [Brain: Double] = [:]
        var privateTokens = 0
        for brain in Brain.allCases { byBrain[brain] = 0 }
        var routingTotal: Double = 0
        var grandTotal: Double = 0

        for call in monthCalls {
            let cost = call.estimatedCostUSD
            guard cost > 0 else { continue }
            byCategory[call.source.spendCategory, default: 0] += cost
            if case .connector = call.kind { grandTotal += cost }
        }
        for total in try monthlyTotals(for: month) {
            grandTotal += total.estimatedCostUSD
            if let brain = total.bucket.brain {
                byBrain[brain, default: 0] += total.estimatedCostUSD
                if brain == .private { privateTokens += total.inputTokens + total.cachedTokens + total.outputTokens }
            } else {
                routingTotal += total.estimatedCostUSD
                byCategory[.routing] = total.estimatedCostUSD
            }
        }

        return SpendSummary(
            month: month,
            budgetUSD: budgetUSD,
            totalEstimatedUSD: grandTotal,
            byCategory: byCategory,
            byBrain: byBrain,
            privateTokens: privateTokens,
            routingEstimatedUSD: routingTotal
        )
    }

    // MARK: Retention

    /// Removes individual Calls older than `days` (default 90 days). Monthly per-Brain totals are kept forever.
    /// Returns the number of Call rows deleted.
    @discardableResult
    public func pruneCallsOlderThan(days: Int = retentionDays, now: Date? = nil) throws -> Int {
        let reference = now ?? clock()
        let cutoff = reference.addingTimeInterval(-TimeInterval(max(0, days)) * 86_400)
        let cutoffMillis = SourceStore.millis(cutoff)
        return try state.withLock { state in
            let db = try state.open()
            let count = try db.query(
                "SELECT COUNT(*) FROM activity_calls WHERE started_ms < ?", [.int(cutoffMillis)]
            ) { Int($0.int64(0)) }.first ?? 0
            if count > 0 {
                try db.run("BEGIN IMMEDIATE", [])
                do {
                    let bodies = try db.query("SELECT body FROM activity_calls WHERE started_ms < ?", [.int(cutoffMillis)]) { $0.blob(0) ?? Data() }
                    for body in bodies {
                        let call = try JSONDecoder().decode(ActivityCall.self, from: body)
                        let saved = try db.query("SELECT body FROM activity_call_accounting WHERE id = ?", [.text(call.id.uuidString)]) { $0.blob(0) ?? Data() }.first
                        let contribution = try saved.map { try JSONDecoder().decode(ActivityContribution.self, from: $0) } ?? ActivityContribution(call: call, calendar: calendar)
                        let covered = try Self.coverage(origin: call.device.rawValue, month: contribution.month, bucket: contribution.bucket, db: db)
                        let mayDelete = contribution.bucket == nil || (contribution.sequence != nil && contribution.sequence! <= covered)
                        try db.run("INSERT OR IGNORE INTO activity_expired_calls (id, body, uploaded) VALUES (?, ?, ?)",
                                   [.text(call.id.uuidString), .blob(try JSONEncoder().encode(contribution)), .int(mayDelete ? 1 : 0)])
                    }
                    try db.run("DELETE FROM activity_calls WHERE started_ms < ?", [.int(cutoffMillis)])
                    try db.run("COMMIT", [])
                } catch {
                    try? db.run("ROLLBACK", [])
                    throw error
                }
            }
            return count
        }
    }

    // MARK: Changes & Per-device values

    /// Streams every Call recorded or synced in from now on.
    public func changes() -> AsyncStream<ActivityCall> {
        let (stream, continuation) = AsyncStream<ActivityCall>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        let open = state.withLock { state in
            guard state.db != nil else { return false }
            state.subscribers[id] = continuation
            return true
        }
        if !open { continuation.finish() }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func localValue(for key: String) throws -> Data? {
        try state.withLock { state in
            try state.open().query("SELECT value FROM activity_local WHERE key = ?", [.text(key)]) {
                $0.blob(0) ?? Data()
            }.first
        }
    }

    public func setLocalValue(_ value: Data?, for key: String) throws {
        try state.withLock { state in
            let db = try state.open()
            if let value {
                try db.run(
                    "INSERT INTO activity_local (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    [.text(key), .blob(value)])
            } else {
                try db.run("DELETE FROM activity_local WHERE key = ?", [.text(key)])
            }
        }
    }

    // MARK: Internals

    private func read(_ sql: String, _ bindings: [Connection.Value]) throws -> [ActivityCall] {
        let bodies = try state.withLock { state in try state.open().query(sql, bindings) { $0.blob(0) ?? Data() } }
        let decoder = JSONDecoder()
        return try bodies.map { try decoder.decode(ActivityCall.self, from: $0) }
    }

    private static func double(from text: String?) -> Double {
        guard let text else { return 0 }
        return Double(text) ?? 0
    }

    private static let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS activity_calls (
            id TEXT PRIMARY KEY,
            started_ms INTEGER NOT NULL,
            month_key TEXT NOT NULL,
            device TEXT NOT NULL,
            body BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS activity_calls_started ON activity_calls (started_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS activity_calls_month ON activity_calls (month_key);
        CREATE TABLE IF NOT EXISTS activity_snapshot_uploads (
            name TEXT PRIMARY KEY, origin TEXT NOT NULL, month TEXT NOT NULL, bucket TEXT NOT NULL, sequence INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS activity_month_snapshots (
            origin TEXT NOT NULL, month TEXT NOT NULL, bucket TEXT NOT NULL, sequence INTEGER NOT NULL,
            body BLOB NOT NULL, PRIMARY KEY (origin, month, bucket)
        );
        CREATE TABLE IF NOT EXISTS activity_call_accounting (
            id TEXT PRIMARY KEY, origin TEXT NOT NULL, sequence INTEGER, body BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS activity_expired_calls (id TEXT PRIMARY KEY, body BLOB NOT NULL, uploaded INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS monthly_brain_totals (
            month TEXT NOT NULL,
            bucket TEXT NOT NULL,
            call_count INTEGER NOT NULL,
            input_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            cached_tokens INTEGER NOT NULL,
            estimated_cost_usd TEXT NOT NULL,
            PRIMARY KEY (month, bucket)
        );
        CREATE TABLE IF NOT EXISTS activity_local (key TEXT PRIMARY KEY, value BLOB NOT NULL);
        """
}
