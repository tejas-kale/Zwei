import Foundation

/// A Source entry's identity: a UUID, also its CloudKit record name once Source syncs.
public struct EntryID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString }
}

/// The device that wrote a Source entry. Breaks ties between entries written at the same time.
public struct DeviceID: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
    public static func < (lhs: DeviceID, rhs: DeviceID) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What a Source entry is. Open-ended: later work adds kinds (Reactions, Items, Posts, Proposals, hand edits) as
/// new constants, so code reading Source must tolerate kinds it does not know.
public struct EntryKind: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    /// A message you sent. It starts a Turn.
    public static let message = EntryKind(rawValue: "message")
    /// Zwei's reply ending a Turn (completed, stopped or failed). Its target is the Turn's message.
    public static let reply = EntryKind(rawValue: "reply")
    /// One tool call made during a Turn. Its target is the Turn's message.
    public static let toolCall = EntryKind(rawValue: "toolCall")
    /// One Item brought into Source by a tool call. Its target is that tool call's entry.
    public static let item = EntryKind(rawValue: "item")
    /// A Post started by Zwei: a Workflow Run result, a failed Run notice, or Zwei's notice about itself.
    public static let post = EntryKind(rawValue: "post")
    /// Appended silently after a Writer run, holding Recent and the Topic notes list for working context.
    public static let memoryUpdated = EntryKind(rawValue: "memoryUpdated")
    /// Content-free operational markers: Runs due while AI Studio has stopped calls remain missed after recovery.
    public static let aiStudioStopped = EntryKind(rawValue: "aiStudioStopped")
    public static let aiStudioResumed = EntryKind(rawValue: "aiStudioResumed")
    /// An emoji Reaction attached to a message, reply or Post. Its target is that entry; its text is the emoji.
    public static let reaction = EntryKind(rawValue: "reaction")
    /// A hand edit saved from the Library ("Your edit"), replacing the edited line's previous citations.
    public static let handEdit = EntryKind(rawValue: "handEdit")
    /// A Proposal card holding all Writes for a Turn, all or nothing.
    public static let proposal = EntryKind(rawValue: "proposal")
    /// Your Confirm of a Proposal. Its target is the Proposal entry.
    public static let proposalConfirm = EntryKind(rawValue: "proposalConfirm")
    /// Your Cancel of a Proposal. Its target is the Proposal entry.
    public static let proposalCancel = EntryKind(rawValue: "proposalCancel")
    /// Short result entry after Writes execute (from a confirmed Proposal or direct permission by message).
    public static let writeResult = EntryKind(rawValue: "writeResult")
    /// Records an Undo of a reversible Write. Its target is the `writeResult` entry.
    public static let writeUndo = EntryKind(rawValue: "writeUndo")
    /// The dated "Forgotten on …" marker Forget leaves in the Chat. Its ``SourceEntry/forget`` lists the entries it
    /// redacts; every device redacts them when the marker lands in its Source (ADR 0001).
    public static let forgotten = EntryKind(rawValue: "forgotten")
    /// A Workflow drafted (or edited, or deleted) in the Chat, waiting for you to confirm it. Holds ``SourceEntry/workflow``.
    public static let workflowDraft = EntryKind(rawValue: "workflowDraft")
    /// Your Confirm of a Workflow draft. Its target is the ``workflowDraft`` entry.
    public static let workflowConfirm = EntryKind(rawValue: "workflowConfirm")
    /// Acknowledges a Post with a related message (the model judged it so). Its target is the Post.
    public static let postAcknowledge = EntryKind(rawValue: "postAcknowledge")
}

/// Why a reply has no (complete) answer.
public enum ReplyFailure: Hashable, Codable, Sendable {
    /// The provider call ran past the engine's watchdog.
    case timedOut
    /// The provider reported an error; the text is its message.
    case providerError(String)
    /// The app stopped while the reply was being written.
    case interrupted

    /// What the reply shows in place of an answer.
    public var message: String {
        switch self {
        case .timedOut: "The model took too long to answer"
        case .providerError(let detail): "Failed: \(detail)"
        case .interrupted: "Interrupted when Zwei closed"
        }
    }

    /// How the error starts when this device's Private model won't load (not enough memory, missing files).
    public static let localModelLoadFailedPrefix = "The local model couldn't load"

    /// Whether the reply failed because this device's Private model wouldn't load: the Chat points to Settings'
    /// Local model row as well as offering Retry.
    public var pointsToLocalModelSettings: Bool {
        if case .providerError(let detail) = self { return detail.contains(Self.localModelLoadFailedPrefix) }
        return false
    }
}

/// How a Turn ended. A reply is written to Source only once its Turn ends, so it is never "streaming" there.
public enum ReplyStatus: Hashable, Codable, Sendable {
    case complete
    /// You stopped the reply; any text so far is kept.
    case stopped
    case failed(ReplyFailure)

    /// Whether Retry can answer the Turn's message again.
    public var isRetryable: Bool {
        switch self {
        case .stopped, .failed: true
        case .complete: false
        }
    }
}

/// One email cited by a reply that read Gmail.
public struct EmailCitation: Hashable, Codable, Sendable {
    public var messageID: String
    public var sender: String
    public var subject: String
    public var date: String

    public init(messageID: String, sender: String, subject: String, date: String) {
        self.messageID = messageID
        self.sender = sender
        self.subject = subject
        self.date = date
    }
}

/// One tool result captured while a Turn ran. (Items, #53, replace these with Source entries of their own.)
public struct ToolResultRecord: Hashable, Codable, Sendable {
    public var toolName: String
    public var text: String

    public init(toolName: String, text: String) {
        self.toolName = toolName
        self.text = text
    }
}

/// One entry in Source, the Chat's append-only record. Entries are never changed once written: a later entry that
/// points at an earlier one (its `target`) is folded onto it in the Chat instead.
///
/// The envelope (`id`, `kind`, `writtenAt`, `device`, `target`) is fixed. The content fields are optional or have
/// defaults so later kinds can add their own without breaking entries already stored.
public struct SourceEntry: Hashable, Codable, Sendable, Identifiable {
    public let id: EntryID
    public let kind: EntryKind
    /// When the writing device wrote it, by its clock, clamped to land after the newest entry it had seen. Whole
    /// milliseconds.
    public let writtenAt: Date
    public let device: DeviceID
    /// The entry this one points back at, such as a reply's message.
    public let target: EntryID?

    /// The text: your message, or the reply's answer (so far, if stopped).
    public var text: String
    /// Replies only: how the Turn ended.
    public var status: ReplyStatus?
    /// Replies only: the model that answered.
    public var author: ModelID?
    /// Replies only: tool results gathered during the Turn.
    public var toolResults: [ToolResultRecord]
    /// Replies only: emails the reply cites.
    public var citations: [EmailCitation]
    /// Replies only: how the Brain was chosen, elapsed time and token counts, for the Brain dot pop-up.
    public var turn: TurnMetadata?
    /// Tool calls only: tool name, arguments and optional summary.
    public var toolCall: ToolCallPayload?
    /// Items only: details, preview, service reference, attachments and version pointer.
    public var item: ItemPayload?
    /// Posts only: originating Workflow (nil for Zwei's notices about itself), notice kind and attention state.
    public var post: PostPayload?
    /// When Forget redacted this entry (``redacted(at:)``); its content is gone and the Chat hides it.
    public var forgottenAt: Date?
    /// Forgotten markers only: the entries (and Items) the marker redacts.
    public var forget: ForgetPayload?
    /// Posts only: the Workflow that produced this Post, if any (from ``post``).
    public var workflowName: String? { post?.workflowName }
    /// Proposals only: the Writes proposed by a Turn, all or nothing.
    public var proposal: ProposalPayload?
    /// Write results and Undos only: per-Write execution outcomes, links and optional Undo records.
    public var writeResult: WriteResultPayload?
    /// Workflow drafts only: the Workflow drafted, edited or deleted.
    public var workflow: WorkflowDraftPayload?

    public init(
        id: EntryID = EntryID(), kind: EntryKind, writtenAt: Date, device: DeviceID, target: EntryID? = nil,
        text: String, status: ReplyStatus? = nil, author: ModelID? = nil, toolResults: [ToolResultRecord] = [],
        citations: [EmailCitation] = [], turn: TurnMetadata? = nil, toolCall: ToolCallPayload? = nil,
        item: ItemPayload? = nil, post: PostPayload? = nil,
        proposal: ProposalPayload? = nil, writeResult: WriteResultPayload? = nil,
        forgottenAt: Date? = nil, forget: ForgetPayload? = nil,
        workflow: WorkflowDraftPayload? = nil
    ) {
        self.id = id
        self.kind = kind
        self.writtenAt = Date(timeIntervalSince1970: (writtenAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        self.device = device
        self.target = target
        self.text = text
        self.status = status
        self.author = author
        self.toolResults = toolResults
        self.citations = citations
        self.turn = turn
        self.toolCall = toolCall
        self.item = item
        self.post = post
        self.proposal = proposal
        self.writeResult = writeResult
        self.forgottenAt = forgottenAt
        self.forget = forget
        self.workflow = workflow
    }

    /// The order of Source: by time written, then device, then id (which only ties for one device's clock glitch).
    public static func ordered(_ lhs: SourceEntry, before rhs: SourceEntry) -> Bool {
        (lhs.writtenAt, lhs.device, lhs.id.rawValue.uuidString) < (rhs.writtenAt, rhs.device, rhs.id.rawValue.uuidString)
    }
}

/// What a new entry holds besides its envelope, which Source fills in when it is appended.
public struct NewEntry: Hashable, Sendable {
    public var kind: EntryKind
    public var target: EntryID?
    public var text: String
    public var status: ReplyStatus?
    public var author: ModelID?
    public var toolResults: [ToolResultRecord]
    public var citations: [EmailCitation]
    public var turn: TurnMetadata?
    public var toolCall: ToolCallPayload?
    public var item: ItemPayload?
    public var post: PostPayload?
    /// Forgotten markers only: what the marker redacts.
    public var forget: ForgetPayload?
    /// Posts only: the Workflow that produced this Post, if any (from ``post``).
    public var workflowName: String? { post?.workflowName }
    public var proposal: ProposalPayload?
    public var writeResult: WriteResultPayload?
    public var workflow: WorkflowDraftPayload?
    /// The id to write it under, when the writer must know it ahead (a Run's Post, whose id derives from its
    /// Workflow and due time so two devices never post the same Run twice). `nil` for a fresh UUID.
    public var id: EntryID?

    public init(
        kind: EntryKind, target: EntryID? = nil, text: String, status: ReplyStatus? = nil, author: ModelID? = nil,
        toolResults: [ToolResultRecord] = [], citations: [EmailCitation] = [], turn: TurnMetadata? = nil,
        toolCall: ToolCallPayload? = nil, item: ItemPayload? = nil, post: PostPayload? = nil,
        proposal: ProposalPayload? = nil, writeResult: WriteResultPayload? = nil,
        forget: ForgetPayload? = nil,
        workflow: WorkflowDraftPayload? = nil, id: EntryID? = nil
    ) {
        self.kind = kind
        self.target = target
        self.text = text
        self.status = status
        self.author = author
        self.toolResults = toolResults
        self.citations = citations
        self.turn = turn
        self.toolCall = toolCall
        self.item = item
        self.post = post
        self.proposal = proposal
        self.writeResult = writeResult
        self.forget = forget
        self.workflow = workflow
        self.id = id
    }

    public static func message(_ text: String) -> NewEntry { NewEntry(kind: .message, text: text) }

    public static func reaction(_ emoji: String, targeting target: EntryID) -> NewEntry {
        NewEntry(kind: .reaction, target: target, text: emoji)
    }

    public static func handEdit(_ text: String, targeting target: EntryID? = nil) -> NewEntry {
        NewEntry(kind: .handEdit, target: target, text: text)
    }

    /// The "Forgotten on …" marker that redacts `entries` (and wipes every stored version of `items`) on every device.
    public static func forgotten(_ entries: [EntryID], items: [ItemReference] = []) -> NewEntry {
        NewEntry(kind: .forgotten, text: "Forgotten", forget: ForgetPayload(entryIDs: entries, items: items))
    }
}

/// One Item by its service reference, covering every version of it.
public struct ItemReference: Hashable, Codable, Sendable {
    public var service: ItemService
    public var serviceID: String

    public init(service: ItemService, serviceID: String) {
        self.service = service
        self.serviceID = serviceID
    }
}

/// What a Forgotten marker redacts: whole Source entries, and Items whose every stored version is wiped.
public struct ForgetPayload: Hashable, Codable, Sendable {
    public var entryIDs: [EntryID]
    public var items: [ItemReference]

    public init(entryIDs: [EntryID], items: [ItemReference] = []) {
        self.entryIDs = entryIDs
        self.items = items
    }
}

extension SourceEntry {
    /// This entry with its content gone: the envelope stays (so order and targets hold), everything you or a model
    /// wrote is cleared, and ``forgottenAt`` is set. Redaction is Source's only rewrite (ADR 0001).
    public func redacted(at date: Date) -> SourceEntry {
        SourceEntry(
            id: id, kind: kind, writtenAt: writtenAt, device: device, target: target, text: "", forgottenAt: date)
    }

    /// Whether Forget redacted this entry.
    public var isForgotten: Bool { forgottenAt != nil }
}
