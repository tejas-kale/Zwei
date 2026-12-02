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
/// Entries are never deleted here, and never updated but for one rewrite: a Forgotten marker (appended or synced in)
/// redacts the entries it lists (ADR 0001).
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
        try Self.migrateIfNeeded(db)
        try Self.rebuildItemRedactions(in: db)
        // Forget must leave no trace: with secure-delete, FTS5 removes a redacted entry's terms from its index rather
        // than recording a tombstone beside them (SQLite 3.42+; older versions keep the default).
        try? db.execute(
            """
            INSERT INTO source_fts (source_fts, rank) VALUES ('secure-delete', 1);
            INSERT INTO item_contents_fts (item_contents_fts, rank) VALUES ('secure-delete', 1);
            """)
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
            var entry = SourceEntry(
                id: draft.id ?? EntryID(), kind: draft.kind, writtenAt: Self.date(millis), device: device, target: draft.target,
                text: draft.text, status: draft.status, author: draft.author, toolResults: draft.toolResults,
                citations: draft.citations, turn: draft.turn, toolCall: draft.toolCall, item: draft.item,
                post: draft.post, proposal: draft.proposal, writeResult: draft.writeResult, forget: draft.forget,
                workflow: draft.workflow)
            entry = try Self.redactedIfNecessary(entry, in: db)
            try Self.write(entry, millis: millis, to: db)
            state.newestMillis = millis
            try Self.applyForget(entry, to: db, state: &state)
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
            citations: entry.citations, turn: entry.turn, toolCall: entry.toolCall, item: entry.item,
            post: entry.post, proposal: entry.proposal, writeResult: entry.writeResult,
            forgottenAt: entry.forgottenAt, forget: entry.forget, workflow: entry.workflow)
        let written = try state.withLock { state -> (SourceEntry, [AsyncStream<SourceEntry>.Continuation])? in
            let db = try state.open()
            let exists = try db.query("SELECT 1 FROM source_entries WHERE id = ?", [.text(entry.id.description)]) {
                _ in true
            }
            guard exists.isEmpty else { return nil }
            // Both the entry ID and the Item reference are durable tombstones: a previously unseen version
            // from a slow device must arrive redacted too.
            let toWrite = try Self.redactedIfNecessary(stored, in: db)
            try Self.write(toWrite, millis: millis, to: db)
            try Self.applyForget(toWrite, to: db, state: &state)
            if millis < state.newestMillis {
                state.reorderCount += 1
                try Self.setLocal(Data(String(state.reorderCount).utf8), for: "source.reorderCount", in: db)
            }
            state.newestMillis = max(state.newestMillis, millis)
            return (toWrite, Array(state.subscribers.values))
        }
        guard let (written, subscribers) = written else { return false }
        for subscriber in subscribers { subscriber.yield(written) }
        return true
    }

    /// How many entries have landed before the newest one already here (late sync), plus one for every Forget. Code
    /// that caches a view of Source by position, such as the engine's kit conversation, rebuilds when this changes.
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

    /// Entries whose text or linked Item full text matches an FTS5 query, best match (BM25) first. Plain words match
    /// as all-of; see SQLite's FTS5 query syntax for more.
    public func search(_ query: String, limit: Int) throws -> [SourceEntry] {
        try read(
            """
            SELECT body FROM (
                SELECT e.id AS id, e.body AS body, bm25(source_fts) AS score
                FROM source_fts
                JOIN source_entries e ON e.rowid = source_fts.rowid
                WHERE source_fts MATCH ?
                UNION ALL
                SELECT e.id AS id, e.body AS body, bm25(item_contents_fts) AS score
                FROM item_contents_fts
                JOIN item_contents c ON c.rowid = item_contents_fts.rowid
                JOIN source_entries e ON e.item_version_id = c.version_id
                WHERE item_contents_fts MATCH ?
            )
            GROUP BY id
            ORDER BY MIN(score)
            LIMIT ?
            """, [.text(query), .text(query), .int(Int64(limit))])
    }

    // MARK: Redaction

    /// Every entry a Forgotten marker in this Source has redacted, including ones not (yet) synced here.
    public func redactedEntryIDs() -> Set<EntryID> {
        let ids =
            (try? state.withLock { state in
                try state.open().query("SELECT id FROM source_redactions") { $0.text(0) ?? "" }
            }) ?? []
        return Set(ids.compactMap(UUID.init(uuidString:)).map(EntryID.init))
    }

    /// Deletes the content rows (entries, submissions, tasks) of every kit conversation in this file but `keeping`,
    /// so a rebuilt working state leaves nothing of the old one behind (ADR 0002: after Forget each device deletes
    /// its kit conversation rows and rebuilds from the redacted Source). Does nothing when the kit's tables are not
    /// in this file (an in-memory Source).
    public func deleteKitConversations(keeping conversation: Int) throws {
        try state.withLock { state in
            let db = try state.open()
            let prefix = Self.kitTablePrefix
            for table in ["entries", "submissions", "tasks"] {
                let name = prefix + table
                let exists = try db.query(
                    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(name)]
                ) { _ in true }
                guard !exists.isEmpty else { continue }
                try db.run("DELETE FROM \(name) WHERE conversation_id != ?", [.int(Int64(conversation))])
            }
        }
    }

    /// Redacts what a Forgotten marker lists, once: each listed entry is rewritten without its content (and recorded,
    /// so a copy that syncs in later is stored redacted), and every stored version of each listed Item is deleted.
    private static func applyForget(_ marker: SourceEntry, to db: Connection, state: inout State) throws {
        guard marker.kind == .forgotten, !marker.isForgotten, let forget = marker.forget else { return }
        let millis = Self.millis(marker.writtenAt)
        for id in forget.entryIDs {
            try db.run(
                "INSERT INTO source_redactions (id, forgotten_ms) VALUES (?, ?) ON CONFLICT(id) DO NOTHING",
                [.text(id.description), .int(millis)])
            let bodies = try db.query("SELECT body FROM source_entries WHERE id = ?", [.text(id.description)]) {
                $0.blob(0) ?? Data()
            }
            guard let body = bodies.first,
                let entry = try? JSONDecoder().decode(SourceEntry.self, from: body), !entry.isForgotten
            else { continue }
            try db.run(
                "UPDATE source_entries SET text = '', body = ?, item_version_id = NULL WHERE id = ?",
                [.blob(try JSONEncoder().encode(entry.redacted(at: marker.writtenAt))), .text(id.description)])
        }
        for item in forget.items { try redactItem(item, at: marker.writtenAt, in: db) }
        state.reorderCount += 1
        try Self.setLocal(Data(String(state.reorderCount).utf8), for: "source.reorderCount", in: db)
    }

    private static func redactedIfNecessary(_ entry: SourceEntry, in db: Connection) throws -> SourceEntry {
        if entry.isForgotten { return entry }
        var date = try db.query("SELECT forgotten_ms FROM source_redactions WHERE id = ?", [.text(entry.id.description)]) { $0.int64(0) }.first
        if date == nil, let item = entry.item {
            date = try db.query("SELECT forgotten_ms FROM item_redactions WHERE service = ? AND service_id = ?",
                                [.text(item.service.rawValue), .text(item.serviceID)]) { $0.int64(0) }.first
        }
        guard let date else { return entry }
        try db.run("INSERT OR IGNORE INTO source_redactions (id, forgotten_ms) VALUES (?, ?)", [.text(entry.id.description), .int(date)])
        return entry.redacted(at: Self.date(date))
    }

    private static func redactItem(_ item: ItemReference, at date: Date, in db: Connection) throws {
        let millis = Self.millis(date)
        try db.run(
            "INSERT INTO item_redactions (service, service_id, forgotten_ms) VALUES (?, ?, ?) ON CONFLICT(service, service_id) DO NOTHING",
            [.text(item.service.rawValue), .text(item.serviceID), .int(millis)])
        try db.run(
            "INSERT OR IGNORE INTO item_content_redactions (version_id) SELECT version_id FROM item_contents WHERE service = ? AND service_id = ?",
            [.text(item.service.rawValue), .text(item.serviceID)])
        let entries = try db.query("SELECT body FROM source_entries WHERE kind = ?", [.text(EntryKind.item.rawValue)]) { $0.blob(0) ?? Data() }
        for body in entries {
            guard let entry = try? JSONDecoder().decode(SourceEntry.self, from: body),
                  let payload = entry.item, payload.service == item.service, payload.serviceID == item.serviceID else { continue }
            try db.run("INSERT OR IGNORE INTO item_content_redactions (version_id) VALUES (?)", [.text(payload.versionID.rawValue)])
            let redacted = try redactedIfNecessary(entry, in: db)
            try db.run("UPDATE source_entries SET text = '', body = ?, item_version_id = NULL WHERE id = ?",
                       [.blob(try JSONEncoder().encode(redacted)), .text(entry.id.description)])
        }
        try db.run("DELETE FROM item_contents WHERE service = ? AND service_id = ?", [.text(item.service.rawValue), .text(item.serviceID)])
    }

    /// Upgrade existing files using the canonical Forget markers, so an asset fetched after upgrading cannot return.
    private static func rebuildItemRedactions(in db: Connection) throws {
        let markers = try db.query("SELECT body FROM source_entries WHERE kind = ?", [.text(EntryKind.forgotten.rawValue)]) { $0.blob(0) ?? Data() }
        for body in markers {
            guard let marker = try? JSONDecoder().decode(SourceEntry.self, from: body), let forget = marker.forget else { continue }
            for item in forget.items { try redactItem(item, at: marker.writtenAt, in: db) }
        }
    }

    // MARK: Item contents

    /// Stores full text for one Item version once, shared by every entry that points at it. Returns `false` if this
    /// exact version is already stored. Never ages.
    @discardableResult
    public func saveItemContent(_ content: ItemContent) throws -> Bool {
        try state.withLock { state in
            let db = try state.open()
            let forgotten = try db.query(
                "SELECT 1 FROM item_redactions WHERE service = ? AND service_id = ?",
                [.text(content.service.rawValue), .text(content.serviceID)]) { _ in true }
            guard forgotten.isEmpty else {
                try db.run("INSERT OR IGNORE INTO item_content_redactions (version_id) VALUES (?)", [.text(content.versionID.rawValue)])
                return false
            }
            let exists = try db.query(
                "SELECT 1 FROM item_contents WHERE version_id = ?", [.text(content.versionID.rawValue)]
            ) { _ in true }
            guard exists.isEmpty else { return false }
            try db.run(
                """
                INSERT INTO item_contents (version_id, service, service_id, text, is_truncated, byte_count, sync_as_asset)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(content.versionID.rawValue),
                    .text(content.service.rawValue),
                    .text(content.serviceID),
                    .text(content.text),
                    .int(content.isTruncated ? 1 : 0),
                    .int(Int64(content.byteCount)),
                    .int(content.syncsAsCloudKitAsset ? 1 : 0),
                ])
            return true
        }
    }

    /// Reads the stored full text for `versionID`, if present.
    public func itemContent(for versionID: ItemVersionID) throws -> ItemContent? {
        try state.withLock { state in
            try state.open().query(
                """
                SELECT version_id, service, service_id, text, is_truncated, byte_count
                FROM item_contents WHERE version_id = ?
                """, [.text(versionID.rawValue)]
            ) { row in
                ItemContent(
                    versionID: ItemVersionID(row.text(0) ?? ""),
                    service: ItemService(rawValue: row.text(1) ?? ""),
                    serviceID: row.text(2) ?? "",
                    text: row.text(3) ?? "",
                    isTruncated: row.int64(4) != 0,
                    byteCount: Int(row.int64(5))
                )
            }.first
        }
    }

    /// Every stored version of an Item identified by `(service, serviceID)`.
    public func itemContents(service: ItemService, serviceID: String) throws -> [ItemContent] {
        try state.withLock { state in
            try state.open().query(
                """
                SELECT version_id, service, service_id, text, is_truncated, byte_count
                FROM item_contents WHERE service = ? AND service_id = ?
                ORDER BY rowid
                """, [.text(service.rawValue), .text(serviceID)]
            ) { row in
                ItemContent(
                    versionID: ItemVersionID(row.text(0) ?? ""),
                    service: ItemService(rawValue: row.text(1) ?? ""),
                    serviceID: row.text(2) ?? "",
                    text: row.text(3) ?? "",
                    isTruncated: row.int64(4) != 0,
                    byteCount: Int(row.int64(5))
                )
            }
        }
    }

    /// Full Item versions this device can send to the cloud. A version is shared by all of its Source entries.
    public func itemContents() throws -> [ItemContent] {
        try state.withLock { state in
            try state.open().query("SELECT version_id, service, service_id, text, is_truncated, byte_count FROM item_contents", []) {
                ItemContent(versionID: ItemVersionID($0.text(0) ?? ""), service: ItemService(rawValue: $0.text(1) ?? ""),
                            serviceID: $0.text(2) ?? "", text: $0.text(3) ?? "", isTruncated: $0.int64(4) != 0,
                            byteCount: Int($0.int64(5)))
            }
        }
    }

    public func isForgottenItem(service: ItemService, serviceID: String) throws -> Bool {
        try state.withLock { state in
            try !state.open().query("SELECT 1 FROM item_redactions WHERE service = ? AND service_id = ?",
                                   [.text(service.rawValue), .text(serviceID)]) { _ in true }.isEmpty
        }
    }

    /// Includes versions received after their Item was forgotten, so their cloud assets are deleted too.
    public func redactedItemVersionIDs() throws -> [ItemVersionID] {
        try state.withLock { state in
            try state.open().query("SELECT version_id FROM item_content_redactions", []) { ItemVersionID($0.text(0) ?? "") }
        }
    }

    /// UTF-8 payload for `versionID`, ready to write to a temporary file for `CKAsset` sync when
    /// ``ItemContent/syncsAsCloudKitAsset`` is `true`.
    public func assetData(for versionID: ItemVersionID) throws -> Data? {
        try itemContent(for: versionID).map { Data($0.text.utf8) }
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

    func read(_ sql: String, _ bindings: [Connection.Value]) throws -> [SourceEntry] {
        let bodies = try state.withLock { state in try state.open().query(sql, bindings) { $0.blob(0) ?? Data() } }
        let decoder = JSONDecoder()
        return try bodies.map { try decoder.decode(SourceEntry.self, from: $0) }
    }

    private static func write(_ entry: SourceEntry, millis: Int64, to db: Connection) throws {
        let body = try JSONEncoder().encode(entry)
        try db.run(
            """
            INSERT INTO source_entries (id, kind, written_ms, device, target, text, body, item_version_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(entry.id.description), .text(entry.kind.rawValue), .int(millis), .text(entry.device.rawValue),
                entry.target.map { .text($0.description) } ?? .null, .text(entry.text), .blob(body),
                entry.item.map { .text($0.versionID.rawValue) } ?? .null,
            ])
    }

    private static func migrateIfNeeded(_ db: Connection) throws {
        let columns = try db.query("PRAGMA table_info(source_entries)") { $0.text(1) ?? "" }
        if !columns.contains("item_version_id") {
            try db.execute("ALTER TABLE source_entries ADD COLUMN item_version_id TEXT;")
        }
        try db.execute(
            "CREATE INDEX IF NOT EXISTS source_entries_item_version ON source_entries (item_version_id);")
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
        PRAGMA secure_delete = ON;
        CREATE TABLE IF NOT EXISTS source_entries (
            rowid INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL,
            written_ms INTEGER NOT NULL,
            device TEXT NOT NULL,
            target TEXT,
            text TEXT NOT NULL,
            body BLOB NOT NULL,
            item_version_id TEXT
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
        CREATE TABLE IF NOT EXISTS item_contents (
            rowid INTEGER PRIMARY KEY,
            version_id TEXT NOT NULL UNIQUE,
            service TEXT NOT NULL,
            service_id TEXT NOT NULL,
            text TEXT NOT NULL,
            is_truncated INTEGER NOT NULL DEFAULT 0,
            byte_count INTEGER NOT NULL DEFAULT 0,
            sync_as_asset INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS item_contents_service_ref ON item_contents (service, service_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS item_contents_fts USING fts5(
            text, content = 'item_contents', content_rowid = 'rowid'
        );
        CREATE TRIGGER IF NOT EXISTS item_contents_fts_insert AFTER INSERT ON item_contents BEGIN
            INSERT INTO item_contents_fts (rowid, text) VALUES (new.rowid, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS item_contents_fts_delete AFTER DELETE ON item_contents BEGIN
            INSERT INTO item_contents_fts (item_contents_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
        END;
        CREATE TABLE IF NOT EXISTS zwei_local (key TEXT PRIMARY KEY, value BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS source_redactions (id TEXT PRIMARY KEY, forgotten_ms INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS item_redactions (
            service TEXT NOT NULL, service_id TEXT NOT NULL, forgotten_ms INTEGER NOT NULL,
            PRIMARY KEY (service, service_id)
        );
        CREATE TABLE IF NOT EXISTS item_content_redactions (version_id TEXT PRIMARY KEY);
        """
}

extension SourceStore {
    public enum Failure: Error, Hashable, Sendable {
        case closed
        case sqlite(code: Int32, message: String)
    }
}
