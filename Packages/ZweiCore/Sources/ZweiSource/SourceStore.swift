import Foundation
import SQLite3
import Synchronization
import ZweiDomain

/// Source on this device: the Chat's append-only record, kept in the per-device Zwei SQLite file.
///
/// One file per device holds:
/// - `source_entries`: every Source entry, forever (a full copy of Source).
/// - `source_fts`: an FTS5 index over entry text, kept in step by triggers.
/// - `zwei_local`: small per-device values that never sync (the engine's working-state pointer, sync state).
/// - PiDurableKit's tables, under the `kit_` prefix (``kitTablePrefix``), which ZweiEngine opens on the same file.
///
/// Entries are never updated or deleted here. Redaction (Forget) will be the only rewrite and gets its own method.
///
/// Order is by time written, then device (``SourceEntry/ordered(_:before:)``). ``append(_:)`` clamps an entry's time
/// to land strictly after the newest entry this device has seen, so a Turn's reply always follows its message.
/// ``insert(_:)`` takes entries written elsewhere (sync) as they are.
///
/// All methods are synchronous and safe from any thread; calls are serialised on one connection.
public final class SourceStore: Sendable {
    /// The prefix PiDurableKit's tables use in this file.
    public static let kitTablePrefix = "kit_"

    /// The file, or `nil` when Source lives in memory (tests, previews).
    public let url: URL?
    /// This device, written on every entry it appends.
    public let device: DeviceID

    private let clock: @Sendable () -> Date
    private let state: Mutex<State>

    private struct State {
        var db: Connection?
        /// The newest time written seen, in milliseconds since 1970.
        var newestMillis: Int64
        var reorderCount: Int
        var subscribers: [UUID: AsyncStream<SourceEntry>.Continuation] = [:]

        func open() throws -> Connection {
            guard let db else { throw Failure.closed }
            return db
        }
    }

    /// Opens (creating if needed) the Source tables in the file at `url`, or in memory when `url` is `nil`.
    public static func open(
        at url: URL?, device: DeviceID, clock: @escaping @Sendable () -> Date = { Date() }
    ) throws -> SourceStore {
        let db = try Connection(path: url?.path(percentEncoded: false) ?? ":memory:")
        try db.execute(Self.schema)
        let newest = try db.query("SELECT MAX(written_ms) FROM source_entries") { $0.int64(0) }.first ?? 0
        let reorders = try db.query("SELECT value FROM zwei_local WHERE key = 'source.reorderCount'") {
            Int(String(decoding: $0.blob(0) ?? Data(), as: UTF8.self)) ?? 0
        }.first ?? 0
        return SourceStore(url: url, device: device, clock: clock, db: db, newest: newest, reorders: reorders)
    }

    private init(
        url: URL?, device: DeviceID, clock: @escaping @Sendable () -> Date, db: Connection, newest: Int64,
        reorders: Int
    ) {
        self.url = url
        self.device = device
        self.clock = clock
        state = Mutex(State(db: db, newestMillis: newest, reorderCount: reorders))
    }

    /// Closes the file and ends every ``changes()`` stream. Further calls throw.
    public func close() {
        let subscribers = state.withLock { state in
            state.db = nil
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }

    // MARK: Writing

    /// Writes a new entry from this device, timed now (clamped after the newest entry seen).
    @discardableResult
    public func append(_ draft: NewEntry) throws -> SourceEntry {
        let now = Self.millis(clock())
        let (entry, subscribers) = try state.withLock { state in
            let db = try state.open()
            let millis = max(now, state.newestMillis + 1)
            let entry = SourceEntry(
                kind: draft.kind, writtenAt: Self.date(millis), device: device, target: draft.target,
                text: draft.text, status: draft.status, author: draft.author, toolResults: draft.toolResults,
                citations: draft.citations, turn: draft.turn)
            try Self.write(entry, millis: millis, to: db)
            state.newestMillis = millis
            return (entry, Array(state.subscribers.values))
        }
        for subscriber in subscribers { subscriber.yield(entry) }
        return entry
    }

    /// Adds an entry another device wrote, as it is. Returns `false` (and changes nothing) if Source already holds
    /// an entry with its id: entries are append-only.
    @discardableResult
    public func insert(_ entry: SourceEntry) throws -> Bool {
        let millis = Self.millis(entry.writtenAt)
        let stored = SourceEntry(
            id: entry.id, kind: entry.kind, writtenAt: Self.date(millis), device: entry.device, target: entry.target,
            text: entry.text, status: entry.status, author: entry.author, toolResults: entry.toolResults,
            citations: entry.citations, turn: entry.turn)
        let subscribers = try state.withLock { state -> [AsyncStream<SourceEntry>.Continuation]? in
            let db = try state.open()
            let exists = try db.query("SELECT 1 FROM source_entries WHERE id = ?", [.text(entry.id.description)]) {
                _ in true
            }
            guard exists.isEmpty else { return nil }
            try Self.write(stored, millis: millis, to: db)
            if millis < state.newestMillis {
                state.reorderCount += 1
                try Self.setLocal(Data(String(state.reorderCount).utf8), for: "source.reorderCount", in: db)
            }
            state.newestMillis = max(state.newestMillis, millis)
            return Array(state.subscribers.values)
        }
        guard let subscribers else { return false }
        for subscriber in subscribers { subscriber.yield(stored) }
        return true
    }

    /// How many entries have landed before the newest one already here (late sync). Code that caches a view of
    /// Source by position, such as the engine's kit conversation, rebuilds when this changes.
    public var reorderCount: Int { state.withLock { $0.reorderCount } }

    // MARK: Reading

    public func entry(_ id: EntryID) throws -> SourceEntry? {
        try read("SELECT body FROM source_entries WHERE id = ?", [.text(id.description)]).first
    }

    /// The newest `limit` entries, oldest first.
    public func newest(_ limit: Int) throws -> [SourceEntry] {
        try read(
            "SELECT body FROM source_entries ORDER BY written_ms DESC, device DESC, id DESC LIMIT ?",
            [.int(Int64(limit))]
        ).reversed()
    }

    /// Up to `limit` entries just before `entry`, oldest first. Empty when `entry` is unknown or the first.
    public func page(before entry: EntryID, limit: Int) throws -> [SourceEntry] {
        try read(
            """
            SELECT body FROM source_entries
            WHERE (written_ms, device, id) < (SELECT written_ms, device, id FROM source_entries WHERE id = ?)
            ORDER BY written_ms DESC, device DESC, id DESC LIMIT ?
            """, [.text(entry.description), .int(Int64(limit))]
        ).reversed()
    }

    /// Every entry after `entry` (every entry when `nil`), oldest first.
    public func entries(after entry: EntryID?) throws -> [SourceEntry] {
        guard let entry else {
            return try read("SELECT body FROM source_entries ORDER BY written_ms, device, id", [])
        }
        return try read(
            """
            SELECT body FROM source_entries
            WHERE (written_ms, device, id) > (SELECT written_ms, device, id FROM source_entries WHERE id = ?)
            ORDER BY written_ms, device, id
            """, [.text(entry.description)])
    }

    /// Entries pointing at `target`, oldest first.
    public func entries(targeting target: EntryID) throws -> [SourceEntry] {
        try read(
            "SELECT body FROM source_entries WHERE target = ? ORDER BY written_ms, device, id",
            [.text(target.description)])
    }

    /// The newest entry of `kind` written by `device`.
    public func newest(_ kind: EntryKind, by device: DeviceID) throws -> SourceEntry? {
        try read(
            """
            SELECT body FROM source_entries WHERE kind = ? AND device = ?
            ORDER BY written_ms DESC, device DESC, id DESC LIMIT 1
            """, [.text(kind.rawValue), .text(device.rawValue)]
        ).first
    }

    /// Entries whose text matches an FTS5 query, best match (BM25) first. Plain words match as all-of; see SQLite's
    /// FTS5 query syntax for more.
    public func search(_ query: String, limit: Int) throws -> [SourceEntry] {
        try read(
            """
            SELECT e.body FROM source_fts JOIN source_entries e ON e.rowid = source_fts.rowid
            WHERE source_fts MATCH ? ORDER BY bm25(source_fts) LIMIT ?
            """, [.text(query), .int(Int64(limit))])
    }

    // MARK: Changes

    /// Every entry added from now on, by ``append(_:)`` or ``insert(_:)``, in the order they were added (not Source
    /// order: a late-synced entry arrives last but sorts earlier).
    public func changes() -> AsyncStream<SourceEntry> {
        let (stream, continuation) = AsyncStream<SourceEntry>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        let open = state.withLock { state in
            guard state.db != nil else { return false }
            state.subscribers[id] = continuation
            return true
        }
        if !open { continuation.finish() }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) } }
        return stream
    }

    // MARK: Per-device values

    /// A value this device keeps for itself; never synced.
    public func localValue(for key: String) throws -> Data? {
        try state.withLock { state in
            try state.open().query("SELECT value FROM zwei_local WHERE key = ?", [.text(key)]) { $0.blob(0) ?? Data() }
                .first
        }
    }

    /// Sets (or with `nil`, removes) a per-device value.
    public func setLocalValue(_ value: Data?, for key: String) throws {
        try state.withLock { state in try Self.setLocal(value, for: key, in: try state.open()) }
    }

    // MARK: Internals

    private func read(_ sql: String, _ bindings: [Connection.Value]) throws -> [SourceEntry] {
        let bodies = try state.withLock { state in try state.open().query(sql, bindings) { $0.blob(0) ?? Data() } }
        let decoder = JSONDecoder()
        return try bodies.map { try decoder.decode(SourceEntry.self, from: $0) }
    }

    private static func write(_ entry: SourceEntry, millis: Int64, to db: Connection) throws {
        let body = try JSONEncoder().encode(entry)
        try db.run(
            """
            INSERT INTO source_entries (id, kind, written_ms, device, target, text, body)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(entry.id.description), .text(entry.kind.rawValue), .int(millis), .text(entry.device.rawValue),
                entry.target.map { .text($0.description) } ?? .null, .text(entry.text), .blob(body),
            ])
    }

    private static func setLocal(_ value: Data?, for key: String, in db: Connection) throws {
        if let value {
            try db.run(
                "INSERT INTO zwei_local (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [.text(key), .blob(value)])
        } else {
            try db.run("DELETE FROM zwei_local WHERE key = ?", [.text(key)])
        }
    }

    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    static func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    private static let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS source_entries (
            rowid INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL,
            written_ms INTEGER NOT NULL,
            device TEXT NOT NULL,
            target TEXT,
            text TEXT NOT NULL,
            body BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS source_entries_order ON source_entries (written_ms, device, id);
        CREATE INDEX IF NOT EXISTS source_entries_target ON source_entries (target);
        CREATE VIRTUAL TABLE IF NOT EXISTS source_fts USING fts5(
            text, content = 'source_entries', content_rowid = 'rowid'
        );
        CREATE TRIGGER IF NOT EXISTS source_fts_insert AFTER INSERT ON source_entries BEGIN
            INSERT INTO source_fts (rowid, text) VALUES (new.rowid, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS source_fts_update AFTER UPDATE OF text ON source_entries BEGIN
            INSERT INTO source_fts (source_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
            INSERT INTO source_fts (rowid, text) VALUES (new.rowid, new.text);
        END;
        CREATE TABLE IF NOT EXISTS zwei_local (key TEXT PRIMARY KEY, value BLOB NOT NULL);
        """
}

extension SourceStore {
    public enum Failure: Error, Hashable, Sendable {
        case closed
        case sqlite(code: Int32, message: String)
    }
}
