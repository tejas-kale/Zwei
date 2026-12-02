import Foundation
import CryptoKit
import ZweiDomain

/// One field value, in the types CloudKit stores natively.
public enum CloudValue: Sendable, Hashable, Codable {
    case string(String)
    case int(Int)
    case date(Date)
    case data(Data)
    /// Decrypted bytes transported as a private-database CKAsset, whose key CloudKit encrypts automatically.
    case asset(Data)

    public var string: String? { if case .string(let value) = self { value } else { nil } }
    public var int: Int? { if case .int(let value) = self { value } else { nil } }
    public var date: Date? { if case .date(let value) = self { value } else { nil } }
    public var data: Data? {
        switch self { case .data(let value), .asset(let value): value; default: nil }
    }

    /// Keep small content in encryptedValues; assets are excluded from CloudKit's inline record-size limit.
    public static func encryptedBytes(_ bytes: Data, inlineLimit: Int = 64 * 1024) -> CloudValue {
        bytes.count > inlineLimit ? .asset(bytes) : .data(bytes)
    }
}

/// A record's identity in the user's CloudKit private database: its zone, record type and record name.
public struct CloudRecordID: Sendable, Hashable, Codable, CustomStringConvertible {
    public var zoneName: String
    public var type: String
    public var name: String

    public init(zoneName: String, type: String, name: String) {
        self.zoneName = zoneName
        self.type = type
        self.name = name
    }

    public var description: String { "\(zoneName)/\(type)/\(name)" }
}

/// The fields CloudKit may store in plain text: envelope metadata and explicitly permitted Post alert metadata.
///
/// Plain fields can be indexed, queried and sorted, which is why timestamps and ids live here. Adding a case is a
/// privacy decision: anything that could hold content belongs in ``EncryptedField`` instead.
public enum PlainField: String, Sendable, Hashable, CaseIterable, Codable {
    /// The entry's kind (for example `message` or `reply`).
    case kind
    /// When the writing device wrote the entry.
    case writtenAt
    /// The device that wrote the entry.
    case device
    /// The target entry's UUID string, when this entry points back at another.
    case target
    /// Post metadata explicitly permitted for visible notification routing and fallback text.
    case phonePushEnabled
    case workflowName
    case alertTitle
    case suppressMacAlert
}

/// The fields CloudKit stores end-to-end encrypted (`CKRecord.encryptedValues`), whether or not Advanced Data
/// Protection is on. Encrypted fields cannot be queried or sorted.
public enum EncryptedField: String, Sendable, Hashable, CaseIterable, Codable {
    /// The entry's text.
    case text
    /// The JSON-encoded entry body (status, failure detail, author, tool results, citations and any future fields).
    case payload
}

/// A record as Zwei writes it: plain metadata and encrypted content, kept apart by type so content cannot be written
/// to a plain field by mistake.
public struct CloudRecord: Sendable, Hashable, Codable {
    public var id: CloudRecordID
    public private(set) var plain: [PlainField: CloudValue] = [:]
    public private(set) var encrypted: [EncryptedField: CloudValue] = [:]

    public init(id: CloudRecordID) {
        self.id = id
    }

    public subscript(plain field: PlainField) -> CloudValue? {
        get { plain[field] }
        set { plain[field] = newValue }
    }

    public subscript(encrypted field: EncryptedField) -> CloudValue? {
        get { encrypted[field] }
        set { encrypted[field] = newValue }
    }
}

/// CloudKit container, zone and record layout for Source sync, plus mapping between ``SourceEntry`` and ``CloudRecord``.
public enum SourceSyncSchema {
    /// The iCloud container shared by iPhone and Mac.
    public static let containerIdentifier = "iCloud.com.tejaskale.zwei"
    /// The private-database zone holding Source entries.
    public static let zoneName = "Source"
    /// v1's private-database zone, deleted once on first launch; its record types stay unused.
    public static let legacyZoneName = "Chats"
    /// CloudKit record type for one Source entry.
    public static let entryRecordType = "SourceEntry"
    public static let itemContentRecordType = "ItemContent"
    private static let itemContentPrefix = "item-content-"

    /// Body records use an opaque version identity, shared by every Source entry referring to that version.
    public static func recordID(for version: ItemVersionID) -> CloudRecordID {
        let digest = SHA256.hash(data: Data(version.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
        return CloudRecordID(zoneName: zoneName, type: itemContentRecordType, name: itemContentPrefix + digest)
    }

    /// CKSyncEngine persists record IDs without types. The reserved prefix restores the content record type.
    public static func recordType(forRecordName name: String) -> String {
        name.hasPrefix(itemContentPrefix) ? itemContentRecordType : entryRecordType
    }

    public static func record(for content: ItemContent) throws -> CloudRecord {
        var record = CloudRecord(id: recordID(for: content.versionID))
        record[encrypted: .payload] = .encryptedBytes(try JSONEncoder().encode(content))
        return record
    }

    public static func itemContent(from record: CloudRecord) throws -> ItemContent? {
        guard record.id.zoneName == zoneName, record.id.type == itemContentRecordType,
              let data = record[encrypted: .payload]?.data else { return nil }
        let content = try JSONDecoder().decode(ItemContent.self, from: data)
        guard record.id == recordID(for: content.versionID) else { return nil }
        return content
    }

    /// The CloudKit record identity for a Source entry: record name equals the entry's UUID string.
    public static func recordID(for id: EntryID) -> CloudRecordID {
        CloudRecordID(zoneName: zoneName, type: entryRecordType, name: id.description)
    }

    /// Encodes a ``SourceEntry`` as a ``CloudRecord``. The permitted Workflow name and alert flag are plain; Post
    /// text and all other content remain end-to-end encrypted.
    public static func record(
        for entry: SourceEntry, phonePushEnabled: Bool = false, suppressMacAlert: Bool = false
    ) throws -> CloudRecord {
        var record = CloudRecord(id: recordID(for: entry.id))
        record[plain: .kind] = .string(entry.kind.rawValue)
        record[plain: .writtenAt] = .date(entry.writtenAt)
        record[plain: .device] = .string(entry.device.rawValue)
        if let target = entry.target {
            record[plain: .target] = .string(target.description)
        }
        if entry.kind == .post {
            record[plain: .phonePushEnabled] = .int(phonePushEnabled ? 1 : 0)
            record[plain: .suppressMacAlert] = .int(suppressMacAlert ? 1 : 0)
            record[plain: .alertTitle] = .string(AlertPolicy.title(
                workflowName: entry.post?.workflowName, isFailure: entry.post?.isFailure ?? false, hasProposal: entry.post?.hasProposal ?? false))
            if let name = entry.post?.workflowName { record[plain: .workflowName] = .string(name) }
        }
        record[encrypted: .text] = .string(entry.text)
        record[encrypted: .payload] = .data(try JSONEncoder().encode(entry))
        return record
    }

    /// Decodes a ``CloudRecord`` into a ``SourceEntry``, or returns `nil` when the record is not a Source entry
    /// (for example an unused v1 record type).
    public static func entry(from record: CloudRecord) throws -> SourceEntry? {
        guard record.id.zoneName == zoneName, record.id.type == entryRecordType else { return nil }
        if let payload = record[encrypted: .payload]?.data {
            var entry = try JSONDecoder().decode(SourceEntry.self, from: payload)
            if record[plain: .suppressMacAlert]?.int == 1 { entry.post?.suppressMacAlert = true }
            return entry
        }
        guard let uuid = UUID(uuidString: record.id.name),
            let kindRaw = record[plain: .kind]?.string,
            let writtenAt = record[plain: .writtenAt]?.date,
            let deviceRaw = record[plain: .device]?.string
        else { return nil }
        let target = record[plain: .target]?.string.flatMap(UUID.init(uuidString:)).map(EntryID.init)
        return SourceEntry(
            id: EntryID(uuid),
            kind: EntryKind(rawValue: kindRaw),
            writtenAt: writtenAt,
            device: DeviceID(deviceRaw),
            target: target,
            text: record[encrypted: .text]?.string ?? ""
        )
    }
}
