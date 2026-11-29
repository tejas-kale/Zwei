import Foundation

/// One field value, in the types CloudKit stores natively.
public enum CloudValue: Sendable, Hashable {
    case string(String)
    case int(Int)
    case date(Date)

    public var string: String? { if case .string(let value) = self { value } else { nil } }
    public var int: Int? { if case .int(let value) = self { value } else { nil } }
    public var date: Date? { if case .date(let value) = self { value } else { nil } }
}

/// A record's identity in Zwei's zone: its record type and record name.
public struct CloudRecordID: Sendable, Hashable, CustomStringConvertible {
    public var type: String
    public var name: String

    public init(type: String, name: String) {
        self.type = type
        self.name = name
    }

    public var description: String { "\(type)/\(name)" }
}

/// The fields CloudKit may store in plain text: metadata only, never anything the user or a model wrote.
///
/// Plain fields can be indexed, queried and sorted, which is why timestamps and ids live here. Adding a case is a
/// privacy decision: anything that could hold content belongs in ``CloudRecord/EncryptedField`` instead.
public enum PlainField: String, Sendable, Hashable, CaseIterable {
    /// The chat a message belongs to.
    case chatID
    case createdAt
    case updatedAt
    /// `user` or `assistant`.
    case role
    /// The privacy label a user message was sent with: `P0`, `P1` or `P2`.
    case label
    /// The provider and model that wrote a reply, such as `apple` and `on-device`.
    case authorProvider
    case authorModel
    /// How a message settled: `complete`, `stopped`, `failed.timedOut`, `failed.providerError` or `failed.interrupted`.
    case status
    /// The chat's tier (`P0`, `P1` or `P2`): its taint, which only ever rises. Devices merge it by taking the higher.
    case tier
    /// When an audit-logged model call happened.
    case timestamp
    /// What an audit-logged model call was for: `classify`, `chat` or `summarise`.
    case kind
    /// The provider id of an audit-logged model call.
    case modelProvider
    /// The model id of an audit-logged model call.
    case modelName
    /// Whether an audit-logged model call ran under zero retention (`1` or `0`).
    case zeroRetention
    /// Input token count of an audit-logged model call.
    case inputTokens
    /// Output token count of an audit-logged model call.
    case outputTokens
    /// Whether an audit-logged model call succeeded (`1` or `0`).
    case succeeded
}

/// The fields CloudKit stores end-to-end encrypted (`CKRecord.encryptedValues`), whether or not Advanced Data
/// Protection is on. Encrypted fields cannot be queried or sorted.
public enum EncryptedField: String, Sendable, Hashable, CaseIterable {
    /// A chat's title.
    case title
    /// A message's text.
    case text
    /// A failed reply's provider error, which may quote what was sent.
    case failureDetail
    /// Reserved for tool results (Gmail and X content) a later ticket stores with a message.
    case toolResults
}

/// A record as Zwei writes it: plain metadata and encrypted content, kept apart by type so content cannot be written
/// to a plain field by mistake.
public struct CloudRecord: Sendable, Hashable {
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

/// An opaque position in the zone's change history.
public struct CloudChangeToken: Sendable, Hashable {
    public var data: Data
    public init(_ data: Data) { self.data = data }
}

/// What changed in the zone since a ``CloudChangeToken``.
public struct CloudChanges: Sendable, Hashable {
    /// The latest version of every record saved since the token.
    public var saved: [CloudRecord]
    /// Every record deleted since the token.
    public var deleted: [CloudRecordID]
    /// Where the next fetch starts.
    public var token: CloudChangeToken

    public init(saved: [CloudRecord], deleted: [CloudRecordID], token: CloudChangeToken) {
        self.saved = saved
        self.deleted = deleted
        self.token = token
    }
}

/// Zwei's zone in the iCloud private database. ``CloudKitDatabase`` is the real one; ``InMemoryCloudDatabase`` the
/// fake that tests share between engines.
public protocol CloudDatabase: Sendable {
    /// Saves (last writer wins) and deletes records.
    func modify(saving: [CloudRecord], deleting: [CloudRecordID]) async throws
    /// Every change since `token`; everything when `token` is `nil`.
    func changes(since token: CloudChangeToken?) async throws -> CloudChanges
}

public struct CloudUnavailable: Error, Hashable, Sendable {
    public init() {}
}
