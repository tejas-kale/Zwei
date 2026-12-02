import Foundation
import Synchronization
import ZweiDomain

/// Syncs Source entries across devices through a `CKSyncEngine`-shaped driver, persisting engine state in
/// ``SourceStore``'s per-device local storage and performing v1's one-off cleanup.
public actor SourceSync {
    /// Local storage key for persisted `CKSyncEngine` state serialization.
    public static let engineStateKey = "sync.ckSyncEngineState"
    /// Local storage key marking that the `"Source"` zone has been created.
    public static let sourceZoneCreatedKey = "sync.sourceZoneCreated"
    /// Local storage key tracking the last local entry ID enqueued for upload.
    public static let lastEnqueuedIDKey = "sync.lastEnqueuedID"
    /// Local storage key marking that v1's `"Chats"` CloudKit zone cleanup has completed once.
    public static let legacyChatsZoneDeletedKey = "migration.v1ChatsZoneDeleted"
    /// Local storage key marking that v1's local files in Application Support have been deleted once.
    public static let legacyLocalFilesDeletedKey = "migration.v1LocalFilesDeleted"

    /// File and directory names created by v1 inside Application Support/Zwei, deleted once on first launch.
    public static let legacyLocalFileNames: [String] = [
        "Chats",
        "working-state.sqlite",
        "working-state.sqlite-wal",
        "working-state.sqlite-shm",
        "audit-log.jsonl",
        "training-examples.jsonl",
        "summary-ratings.jsonl",
    ]

    private let source: SourceStore
    private let engineFactory: SyncEngineFactory
    private let phonePushEnabled: @Sendable (SourceEntry) -> Bool
    private let suppressMacAlert: @Sendable (SourceEntry) -> Bool
    private var engine: (any SyncEngineDriver)?
    private var changeWatcher: Task<Void, Never>?
    /// Entry IDs currently being inserted from remote CloudKit changes, so the local change watcher skips them.
    private var remoteInserted: Set<EntryID> = []
    /// Entry IDs already enqueued in this session, avoiding duplicate pending saves.
    private var enqueuedInSession: Set<EntryID> = []
    private var enqueuedContent: Set<ItemVersionID> = []
    private var contentVersions: [String: ItemVersionID] = [:]

    public init(
        source: SourceStore, engineFactory: @escaping SyncEngineFactory,
        phonePushEnabled: @escaping @Sendable (SourceEntry) -> Bool = { _ in false },
        suppressMacAlert: @escaping @Sendable (SourceEntry) -> Bool = { _ in false }
    ) {
        self.source = source
        self.engineFactory = engineFactory
        self.phonePushEnabled = phonePushEnabled
        self.suppressMacAlert = suppressMacAlert
    }

    private func pushDecision(for entry: SourceEntry) -> Bool {
        guard entry.kind == .post else { return false }
        let key = "sync.phonePush.\(entry.id)"
        if let saved = try? source.localValue(for: key), let byte = saved.first { return byte == 1 }
        let enabled = phonePushEnabled(entry)
        try? source.setLocalValue(Data([enabled ? 1 : 0]), for: key)
        return enabled
    }

    private func suppressMacDecision(for entry: SourceEntry) -> Bool {
        guard entry.kind == .post else { return false }
        let key = "sync.suppressMacAlert.\(entry.id)"
        if let saved = try? source.localValue(for: key), let byte = saved.first { return byte == 1 }
        let suppress = suppressMacAlert(entry)
        try? source.setLocalValue(Data([suppress ? 1 : 0]), for: key)
        return suppress
    }

    /// Starts syncing: restores persisted engine state, schedules the `"Source"` zone and one-off v1 `"Chats"` zone
    /// deletion if needed, and begins watching local Source appends.
    public func start() async throws {
        guard engine == nil else { return }

        // Restore content identities before the driver can ask for a persisted pending batch.
        for content in try source.itemContents() {
            contentVersions[SourceSyncSchema.recordID(for: content.versionID).name] = content.versionID
        }
        let savedState = try source.localValue(for: Self.engineStateKey)
        let bridge = DelegateBridge(owner: self)
        let driver = try engineFactory(savedState, bridge)
        self.engine = driver

        // Subscribe to local Source changes before scanning existing entries so nothing is missed.
        let changes = source.changes()
        changeWatcher = Task { [weak self] in
            for await entry in changes {
                await self?.handleLocalChange(entry)
            }
        }

        // Ensure the new "Source" zone exists.
        if (try? source.localValue(for: Self.sourceZoneCreatedKey)) == nil {
            await driver.add(pendingDatabaseChanges: [.saveZone(SourceSyncSchema.zoneName)])
        }

        // One-off cleanup of v1's "Chats" zone records.
        if (try? source.localValue(for: Self.legacyChatsZoneDeletedKey)) == nil {
            await driver.add(pendingDatabaseChanges: [.deleteZone(SourceSyncSchema.legacyZoneName)])
        }

        // Enqueue any local entries written before sync started.
        await enqueuePendingLocalEntries()
        await enqueuePendingItemContents()
    }

    /// Stops watching local changes and shuts down the sync engine driver.
    public func stop() async {
        changeWatcher?.cancel()
        changeWatcher = nil
        if let engine {
            await engine.stop()
        }
        engine = nil
    }

    /// Sends pending local changes and fetches remote changes.
    public func syncNow() async throws {
        try await sendChanges()
        try await fetchChanges()
    }

    /// Enqueues any newly appended local entries and asks the engine to send pending changes.
    public func sendChanges() async throws {
        guard let engine else { return }
        await enqueuePendingLocalEntries()
        await enqueuePendingItemContents()
        try await engine.sendChanges()
    }

    /// Asks the engine to fetch remote changes and apply them to ``SourceStore``.
    public func fetchChanges() async throws {
        guard let engine else { return }
        try await engine.fetchChanges()
    }

    // MARK: One-off v1 local file cleanup

    /// Deletes v1's local files (`Chats/`, `working-state.sqlite*`, `audit-log.jsonl`, `training-examples.jsonl`,
    /// `summary-ratings.jsonl`) inside `directory` once, recording completion in `store`'s per-device local values.
    ///
    /// Leaves v2's `Zwei.sqlite` untouched. Returns the names of items actually removed on this call.
    @discardableResult
    public static func deleteLegacyLocalFilesOnce(
        in directory: URL,
        store: SourceStore,
        fileManager: FileManager = .default
    ) throws -> [String] {
        if try store.localValue(for: legacyLocalFilesDeletedKey) != nil {
            return []
        }
        var removed: [String] = []
        for name in legacyLocalFileNames {
            let target = directory.appendingPathComponent(name)
            if fileManager.fileExists(atPath: target.path) {
                try fileManager.removeItem(at: target)
                removed.append(name)
            }
        }
        try store.setLocalValue(Data([1]), for: legacyLocalFilesDeletedKey)
        return removed
    }

    // MARK: Local change handling

    private func handleLocalChange(_ entry: SourceEntry) async {
        if remoteInserted.remove(entry.id) != nil {
            return
        }
        guard entry.device == source.device, !enqueuedInSession.contains(entry.id) else { return }
        enqueuedInSession.insert(entry.id)
        _ = pushDecision(for: entry)
        _ = suppressMacDecision(for: entry)
        if entry.item != nil { await enqueuePendingItemContents() }
        await engine?.add(
            pendingRecordZoneChanges: [.saveRecord(SourceSyncSchema.recordID(for: entry.id))]
                + redactionDeletes(for: entry))
        saveLastEnqueuedID(entry.id)
    }

    /// A Forgotten marker written here also deletes the CloudKit records of the entries it redacts, whichever device
    /// wrote them, so no content stays in iCloud. Other devices redact on receiving the marker.
    private func redactionDeletes(for entry: SourceEntry) -> [PendingRecordZoneChange] {
        guard entry.kind == .forgotten, let forget = entry.forget else { return [] }
        return Set(forget.entryIDs + source.redactedEntryIDs()).map { .deleteRecord(SourceSyncSchema.recordID(for: $0)) }
            + ((try? source.redactedItemVersionIDs()) ?? []).map { .deleteRecord(SourceSyncSchema.recordID(for: $0)) }
    }

    private func enqueuePendingItemContents() async {
        guard let engine else { return }
        var changes: [PendingRecordZoneChange] = []
        for content in (try? source.itemContents()) ?? [] {
            contentVersions[SourceSyncSchema.recordID(for: content.versionID).name] = content.versionID
            if enqueuedContent.insert(content.versionID).inserted {
                changes.append(.saveRecord(SourceSyncSchema.recordID(for: content.versionID)))
            }
        }
        changes += ((try? source.redactedItemVersionIDs()) ?? []).map { .deleteRecord(SourceSyncSchema.recordID(for: $0)) }
        if !changes.isEmpty { await engine.add(pendingRecordZoneChanges: changes) }
    }

    private func receive(_ record: CloudRecord) async {
        if let content = try? SourceSyncSchema.itemContent(from: record) {
            // Save also remembers rejected versions, so replayed assets are removed from the cloud.
            let forgotten = (try? source.isForgottenItem(service: content.service, serviceID: content.serviceID)) == true
            _ = try? source.saveItemContent(content)
            if forgotten {
                await engine?.add(pendingRecordZoneChanges: [.deleteRecord(record.id)])
            } else {
                contentVersions[record.id.name] = content.versionID
                enqueuedContent.insert(content.versionID)
            }
            return
        }
        guard let entry = try? SourceSyncSchema.entry(from: record) else { return }
        remoteInserted.insert(entry.id)
        let inserted = (try? source.insert(entry)) ?? false
        if !inserted { remoteInserted.remove(entry.id) }
        if entry.kind == .forgotten {
            await engine?.add(pendingRecordZoneChanges: redactionDeletes(for: entry))
        } else if (try? source.entry(entry.id))?.isForgotten == true {
            await engine?.add(pendingRecordZoneChanges: [.deleteRecord(record.id)])
        }
    }

    private func enqueuePendingLocalEntries() async {
        guard let engine else { return }
        let cursor = loadLastEnqueuedID()
        guard let entries = try? source.entries(after: cursor) else { return }
        var toSave: [PendingRecordZoneChange] = []
        var newestLocalID = cursor
        for entry in entries where entry.device == source.device {
            if !enqueuedInSession.contains(entry.id) {
                enqueuedInSession.insert(entry.id)
                _ = pushDecision(for: entry)
                _ = suppressMacDecision(for: entry)
                toSave.append(.saveRecord(SourceSyncSchema.recordID(for: entry.id)))
                toSave.append(contentsOf: redactionDeletes(for: entry))
            }
            newestLocalID = entry.id
        }
        if !toSave.isEmpty {
            await engine.add(pendingRecordZoneChanges: toSave)
        }
        if newestLocalID != cursor, let newestLocalID {
            saveLastEnqueuedID(newestLocalID)
        }
    }

    private func loadLastEnqueuedID() -> EntryID? {
        guard let data = try? source.localValue(for: Self.lastEnqueuedIDKey),
            let string = String(data: data, encoding: .utf8),
            let uuid = UUID(uuidString: string)
        else { return nil }
        return EntryID(uuid)
    }

    private func saveLastEnqueuedID(_ id: EntryID) {
        try? source.setLocalValue(Data(id.description.utf8), for: Self.lastEnqueuedIDKey)
    }

    // MARK: SyncEngineDelegate forwarding

    private func handleEvent(_ event: SyncEngineEvent) async {
        switch event {
        case .stateUpdate(let data):
            try? source.setLocalValue(data, for: Self.engineStateKey)

        case .fetchedRecordZoneChanges(let modifications, _):
            // Forget wins even when an old asset and its marker arrive in the same fetch. Bodies are available
            // before Item entries are announced to readers, regardless of CloudKit's record ordering.
            let markers = modifications.filter { (try? SourceSyncSchema.entry(from: $0))?.kind == .forgotten }
            for record in markers { await receive(record) }
            for record in modifications where record.id.type == SourceSyncSchema.itemContentRecordType { await receive(record) }
            for record in modifications where record.id.type != SourceSyncSchema.itemContentRecordType
                && (try? SourceSyncSchema.entry(from: record))?.kind != .forgotten { await receive(record) }

        case .sentDatabaseChanges(let savedZones, _, let deletedZones, let failedZoneDeletes):
            if savedZones.contains(SourceSyncSchema.zoneName) {
                try? source.setLocalValue(Data([1]), for: Self.sourceZoneCreatedKey)
            }
            if deletedZones.contains(SourceSyncSchema.legacyZoneName) {
                try? source.setLocalValue(Data([1]), for: Self.legacyChatsZoneDeletedKey)
            }
            for failure in failedZoneDeletes where failure.zoneName == SourceSyncSchema.legacyZoneName {
                if failure.code == .zoneNotFound || failure.code == .userDeletedZone {
                    try? source.setLocalValue(Data([1]), for: Self.legacyChatsZoneDeletedKey)
                }
            }

        case .sentRecordZoneChanges(_, let failedSaves, _, _):
            var needsZoneSave = false
            var retryRecords: [PendingRecordZoneChange] = []
            for failure in failedSaves {
                switch failure.code {
                case .zoneNotFound, .userDeletedZone:
                    needsZoneSave = true
                    retryRecords.append(.saveRecord(failure.record.id))
                case .serverRecordChanged:
                    // Source entries are append-only: accept the server copy if present.
                    if let serverRecord = failure.serverRecord { await receive(serverRecord) }
                case .unknownItem, .networkUnavailable, .notAuthenticated, .other:
                    break
                }
            }
            if needsZoneSave {
                try? source.setLocalValue(nil, for: Self.sourceZoneCreatedKey)
                await engine?.add(pendingDatabaseChanges: [.saveZone(SourceSyncSchema.zoneName)])
            }
            if !retryRecords.isEmpty {
                await engine?.add(pendingRecordZoneChanges: retryRecords)
            }

        case .accountChange(let change):
            switch change {
            case .signIn:
                try? source.setLocalValue(nil, for: Self.sourceZoneCreatedKey)
                await engine?.add(pendingDatabaseChanges: [.saveZone(SourceSyncSchema.zoneName)])
                enqueuedInSession.removeAll()
                enqueuedContent.removeAll()
                try? source.setLocalValue(nil, for: Self.lastEnqueuedIDKey)
                await enqueuePendingLocalEntries()
                await enqueuePendingItemContents()
            case .signOut, .switchAccounts:
                break
            }
        }
    }

    private func nextRecordZoneChangeBatch(pendingChanges: [PendingRecordZoneChange]) async -> SyncRecordBatch? {
        var recordsToSave: [CloudRecord] = []
        var recordIDsToDelete: [CloudRecordID] = []
        var staleChanges: [PendingRecordZoneChange] = []

        for change in pendingChanges {
            switch change {
            case .saveRecord(let id):
                if id.type == SourceSyncSchema.itemContentRecordType {
                    if let version = contentVersions[id.name], let content = try? source.itemContent(for: version),
                       let record = try? SourceSyncSchema.record(for: content) {
                        recordsToSave.append(record)
                    } else {
                        // Forget can erase a body after it was queued; never upload its earlier asset.
                        recordIDsToDelete.append(id)
                    }
                    continue
                }
                guard id.zoneName == SourceSyncSchema.zoneName,
                    id.type == SourceSyncSchema.entryRecordType,
                    let uuid = UUID(uuidString: id.name),
                    let entry = try? source.entry(EntryID(uuid)),
                    let record = try? SourceSyncSchema.record(for: entry, phonePushEnabled: pushDecision(for: entry), suppressMacAlert: suppressMacDecision(for: entry))
                else {
                    staleChanges.append(change)
                    continue
                }
                if entry.isForgotten {
                    // Forgotten before it was sent: never upload it; make sure no copy stays in iCloud.
                    recordIDsToDelete.append(id)
                } else {
                    recordsToSave.append(record)
                }
            case .deleteRecord(let id):
                recordIDsToDelete.append(id)
            }
        }

        if !staleChanges.isEmpty {
            await engine?.remove(pendingRecordZoneChanges: staleChanges)
        }
        guard !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { return nil }
        return SyncRecordBatch(recordsToSave: recordsToSave, recordIDsToDelete: recordIDsToDelete)
    }

    private final class DelegateBridge: SyncEngineDelegate, Sendable {
        private struct WeakOwner {
            weak var value: SourceSync?
        }

        private let owner: Mutex<WeakOwner>

        init(owner: SourceSync) {
            self.owner = Mutex(WeakOwner(value: owner))
        }

        func handleEvent(_ event: SyncEngineEvent) async {
            let target = owner.withLock { $0.value }
            await target?.handleEvent(event)
        }

        func nextRecordZoneChangeBatch(pendingChanges: [PendingRecordZoneChange]) async -> SyncRecordBatch? {
            let target = owner.withLock { $0.value }
            return await target?.nextRecordZoneChangeBatch(pendingChanges: pendingChanges)
        }
    }
}
