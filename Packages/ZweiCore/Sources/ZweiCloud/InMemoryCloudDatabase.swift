import Foundation

/// A fake iCloud private database for tests and previews. Several engines can share one, as two devices share an
/// iCloud account.
///
/// It keeps every write, so tests can check which fields went to plain and which to encrypted storage.
public actor InMemoryCloudDatabase: CloudDatabase {
    private var records: [CloudRecordID: CloudRecord] = [:]
    /// The sequence number of each record's latest change; deleted records keep theirs.
    private var changedAt: [CloudRecordID: Int] = [:]
    private var sequence = 0
    private var history: [CloudRecord] = []
    private var offline = false

    public init() {}

    /// Every record ever saved, oldest first, exactly as written.
    public var writes: [CloudRecord] { history }

    /// The records in the zone now.
    public var current: [CloudRecord] { Array(records.values) }

    /// While offline, every call throws ``CloudUnavailable``.
    public func setOffline(_ offline: Bool) { self.offline = offline }

    public func modify(saving: [CloudRecord], deleting: [CloudRecordID]) throws {
        guard !offline else { throw CloudUnavailable() }
        for record in saving {
            sequence += 1
            records[record.id] = record
            changedAt[record.id] = sequence
            history.append(record)
        }
        for id in deleting {
            sequence += 1
            records[id] = nil
            changedAt[id] = sequence
        }
    }

    public func changes(since token: CloudChangeToken?) throws -> CloudChanges {
        guard !offline else { throw CloudUnavailable() }
        let start = token.flatMap { Int(String(decoding: $0.data, as: UTF8.self)) } ?? 0
        let changed = changedAt.filter { $0.value > start }.sorted { $0.value < $1.value }.map(\.key)
        return CloudChanges(
            saved: changed.compactMap { records[$0] },
            deleted: changed.filter { records[$0] == nil },
            token: CloudChangeToken(Data(String(sequence).utf8)))
    }
}
