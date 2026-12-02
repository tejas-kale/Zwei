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

    init(call: ActivityCall, calendar: Calendar) {
        id = call.id
        month = YearMonth.from(call.startedAt, calendar: calendar)
        bucket = call.modelBucket
        input = call.inputTokens ?? 0
        output = call.outputTokens ?? 0
        cached = call.cachedTokens ?? 0
        cost = call.estimatedCostUSD
    }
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
        let millis = SourceStore.millis(call.startedAt)
        let monthKey = YearMonth.from(call.startedAt, calendar: calendar).key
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

                try Self.addTotal(ActivityContribution(call: call, calendar: calendar), db: db)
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

    func insertContribution(_ contribution: ActivityContribution) throws {
        try state.withLock { state in
            let db = try state.open()
            let id = contribution.id.uuidString
            let exists = try db.query("SELECT 1 FROM activity_calls WHERE id = ? UNION ALL SELECT 1 FROM activity_expired_calls WHERE id = ?", [.text(id), .text(id)]) { _ in true }
            guard exists.isEmpty else { return }
            try db.run("BEGIN IMMEDIATE", [])
            do {
                try Self.addTotal(contribution, db: db)
                try db.run("INSERT INTO activity_expired_calls (id, body, uploaded) VALUES (?, ?, 1)", [.text(id), .blob(try JSONEncoder().encode(contribution))])
                try db.run("COMMIT", [])
            } catch { try? db.run("ROLLBACK", []); throw error }
        }
    }

    func pendingContributions() throws -> [ActivityContribution] {
        let bodies = try state.withLock { state in
            try state.open().query("SELECT body FROM activity_expired_calls WHERE uploaded = 0", []) { $0.blob(0) ?? Data() }
        }
        return try bodies.map { try JSONDecoder().decode(ActivityContribution.self, from: $0) }
    }

    func markContributionUploaded(_ id: UUID) throws {
        try state.withLock { state in
            try state.open().run("UPDATE activity_expired_calls SET uploaded = 1 WHERE id = ?", [.text(id.uuidString)])
        }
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
                        let contribution = ActivityContribution(call: call, calendar: calendar)
                        try db.run("INSERT OR IGNORE INTO activity_expired_calls (id, body) VALUES (?, ?)",
                                   [.text(call.id.uuidString), .blob(try JSONEncoder().encode(contribution))])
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
