import Foundation
import SQLite3
import Synchronization
import ZweiDomain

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
            let exists = try db.query("SELECT 1 FROM activity_calls WHERE id = ?", [.text(call.id.uuidString)]) {
                _ in true
            }
            guard exists.isEmpty else { return nil }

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

            if let bucket = call.modelBucket {
                let existing = try db.query(
                    """
                    SELECT call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd
                    FROM monthly_brain_totals WHERE month = ? AND bucket = ?
                    """,
                    [.text(monthKey), .text(bucket.rawValue)]
                ) { row in
                    (
                        Int(row.int64(0)),
                        Int(row.int64(1)),
                        Int(row.int64(2)),
                        Int(row.int64(3)),
                        Self.double(from: row.text(4))
                    )
                }.first

                let count = (existing?.0 ?? 0) + 1
                let input = (existing?.1 ?? 0) + (call.inputTokens ?? 0)
                let output = (existing?.2 ?? 0) + (call.outputTokens ?? 0)
                let cached = (existing?.3 ?? 0) + (call.cachedTokens ?? 0)
                let cost = (existing?.4 ?? 0) + call.estimatedCostUSD

                try db.run(
                    """
                    INSERT INTO monthly_brain_totals (month, bucket, call_count, input_tokens, output_tokens, cached_tokens, estimated_cost_usd)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(month, bucket) DO UPDATE SET
                        call_count = excluded.call_count,
                        input_tokens = excluded.input_tokens,
                        output_tokens = excluded.output_tokens,
                        cached_tokens = excluded.cached_tokens,
                        estimated_cost_usd = excluded.estimated_cost_usd
                    """,
                    [
                        .text(monthKey),
                        .text(bucket.rawValue),
                        .int(Int64(count)),
                        .int(Int64(input)),
                        .int(Int64(output)),
                        .int(Int64(cached)),
                        .text(String(cost)),
                    ])
            }
            return Array(state.subscribers.values)
        }
        guard let subscribers else { return false }
        for subscriber in subscribers { subscriber.yield(call) }
        return true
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
    /// and by Brain. Falls back to permanent monthly totals when individual Calls have been pruned after 90 days.
    public func spendSummary(for month: YearMonth, budgetUSD: Double?) throws -> SpendSummary {
        let monthCalls = try calls(in: month)
        var byCategory: [SpendCategory: Double] = [:]
        for category in SpendCategory.allCases { byCategory[category] = 0 }
        var byBrain: [Brain: Double] = [:]
        for brain in Brain.allCases { byBrain[brain] = 0 }
        var routingTotal: Double = 0
        var grandTotal: Double = 0

        if !monthCalls.isEmpty {
            for call in monthCalls {
                let cost = call.estimatedCostUSD
                guard cost > 0 else { continue }
                grandTotal += cost
                byCategory[call.source.spendCategory, default: 0] += cost
                switch call.kind {
                case .gemini(let brain):
                    byBrain[brain, default: 0] += cost
                case .routing:
                    routingTotal += cost
                case .connector:
                    break
                }
            }
        } else {
            let totals = try monthlyTotals(for: month)
            for total in totals {
                grandTotal += total.estimatedCostUSD
                if let brain = total.bucket.brain {
                    byBrain[brain, default: 0] += total.estimatedCostUSD
                } else {
                    routingTotal += total.estimatedCostUSD
                    byCategory[.routing, default: 0] += total.estimatedCostUSD
                }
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
                try db.run("DELETE FROM activity_calls WHERE started_ms < ?", [.int(cutoffMillis)])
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
