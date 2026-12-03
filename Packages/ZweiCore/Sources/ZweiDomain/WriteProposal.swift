import Foundation

/// A connected service that Zwei can make Writes against.
public enum WriteService: String, Hashable, Codable, Sendable, CaseIterable {
    case gmail
    case calendar
    case github
    case x
    case reminders

    public var displayName: String {
        switch self {
        case .gmail: "Gmail"
        case .calendar: "Google Calendar"
        case .github: "GitHub"
        case .x: "X"
        case .reminders: "Reminders"
        }
    }
}

/// The specific kind of Write operation at a connected service.
public enum WriteKind: String, Hashable, Codable, Sendable {
    case gmailArchive
    case gmailMarkRead
    case gmailMarkUnread
    case gmailModifyLabels
    case gmailSend
    case calendarMoveEvent
    case calendarCreateEvent
    case calendarDeleteEvent
    case githubAddComment
    case githubSetLabels
    case githubUpdateIssueState
    case xPost
    case xBookmark
    case xRemoveBookmark
    case remindersCreate
    case remindersComplete
    case remindersUncomplete
    case remindersReschedule
    case remindersEdit
    case remindersDelete

    /// Whether the service allows undoing this Write for a few minutes after execution.
    ///
    /// Undo is available for read state, labels, archive, calendar moves, bookmarks and every Reminders Write
    /// (undoing a delete recreates the Reminder); never for sent mail or public posts/comments.
    public var supportsUndo: Bool {
        switch self {
        case .gmailArchive, .gmailMarkRead, .gmailMarkUnread, .gmailModifyLabels,
            .calendarMoveEvent, .githubSetLabels, .xBookmark, .xRemoveBookmark,
            .remindersCreate, .remindersComplete, .remindersUncomplete, .remindersReschedule, .remindersEdit,
            .remindersDelete:
            true
        case .gmailSend, .xPost, .githubAddComment,
            .calendarCreateEvent, .calendarDeleteEvent, .githubUpdateIssueState:
            false
        }
    }
}

/// Pointer to the remote object a Write targets, with a state fingerprint captured when a Proposal was created so
/// Confirm can re-read the target and make a fresh Proposal if it changed.
public struct WriteTargetReference: Hashable, Codable, Sendable {
    public var service: WriteService
    public var serviceID: String
    public var secondaryID: String?
    public var fingerprint: String

    public init(service: WriteService, serviceID: String, secondaryID: String? = nil, fingerprint: String) {
        self.service = service
        self.serviceID = serviceID
        self.secondaryID = secondaryID
        self.fingerprint = fingerprint
    }
}

/// One planned Write inside a ``ProposalPayload``.
public struct WriteOperation: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public var service: WriteService
    public var kind: WriteKind
    public var toolName: String
    public var arguments: [String: String]
    public var summary: String
    public var details: [ItemDetail]
    public var targetRef: WriteTargetReference?

    public init(
        id: UUID = UUID(),
        service: WriteService,
        kind: WriteKind,
        toolName: String,
        arguments: [String: String],
        summary: String,
        details: [ItemDetail] = [],
        targetRef: WriteTargetReference? = nil
    ) {
        self.id = id
        self.service = service
        self.kind = kind
        self.toolName = toolName
        self.arguments = arguments
        self.summary = summary
        self.details = details
        self.targetRef = targetRef
    }
}

/// How to reverse a completed Write within a short time window (read state, labels, calendar moves, bookmarks).
public struct WriteUndoRecord: Hashable, Codable, Sendable {
    /// Default Undo window: 5 minutes.
    public static let defaultWindow: TimeInterval = 5 * 60

    public var undoToolName: String
    public var undoArguments: [String: String]
    public var summary: String
    public var expiresAt: Date

    public init(undoToolName: String, undoArguments: [String: String], summary: String, expiresAt: Date) {
        self.undoToolName = undoToolName
        self.undoArguments = undoArguments
        self.summary = summary
        self.expiresAt = expiresAt
    }

    public func isAvailable(at now: Date = Date()) -> Bool {
        now < expiresAt
    }
}

/// Outcome of executing one ``WriteOperation``.
public struct WriteExecutionResult: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public var summary: String
    public var url: URL?
    public var succeeded: Bool
    public var errorMessage: String?
    public var undo: WriteUndoRecord?

    public init(
        id: UUID = UUID(),
        summary: String,
        url: URL? = nil,
        succeeded: Bool,
        errorMessage: String? = nil,
        undo: WriteUndoRecord? = nil
    ) {
        self.id = id
        self.summary = summary
        self.url = url
        self.succeeded = succeeded
        self.errorMessage = errorMessage
        self.undo = undo
    }
}

/// Payload on a ``EntryKind/proposal`` Source entry: all Writes proposed by a Turn, all or nothing.
public struct ProposalPayload: Hashable, Codable, Sendable {
    public var writes: [WriteOperation]
    /// Earlier open Proposal replaced by this revision or stale-target refresh, if any.
    public var supersedes: EntryID?
    /// Explanation when this Proposal was created because a target changed on Confirm.
    public var staleReason: String?
    /// The Turn that produced this Proposal, if any.
    public var turnID: EntryID?

    public init(
        writes: [WriteOperation],
        supersedes: EntryID? = nil,
        staleReason: String? = nil,
        turnID: EntryID? = nil
    ) {
        self.writes = writes
        self.supersedes = supersedes
        self.staleReason = staleReason
        self.turnID = turnID
    }
}

/// Payload on a ``EntryKind/writeResult`` (or ``EntryKind/writeUndo``) Source entry.
public struct WriteResultPayload: Hashable, Codable, Sendable {
    /// The Proposal this result came from, or `nil` if the Write ran directly via permission by message.
    public var proposalID: EntryID?
    public var results: [WriteExecutionResult]

    public init(proposalID: EntryID? = nil, results: [WriteExecutionResult]) {
        self.proposalID = proposalID
        self.results = results
    }

    public var allSucceeded: Bool {
        !results.isEmpty && results.allSatisfy(\.succeeded)
    }

    public var hasPartialFailure: Bool {
        results.contains(where: \.succeeded) && results.contains(where: { !$0.succeeded })
    }

    public var failedWriteIDs: [UUID] {
        results.filter { !$0.succeeded }.map(\.id)
    }
}

/// Folded lifecycle state of a ``EntryKind/proposal`` entry in ``ChatTimeline``.
public enum ProposalState: Hashable, Sendable {
    case open
    case confirmed(by: DeviceID, at: Date)
    case completed(resultEntry: SourceEntry)
    /// A completed CloudKit claim, before this device receives its result through Source sync.
    case completedElsewhere(by: DeviceID)
    case partiallyFailed(resultEntry: SourceEntry)
    case failed(resultEntry: SourceEntry)
    case cancelled(by: DeviceID, at: Date)
    case superseded(by: EntryID)

    public var isOpen: Bool {
        if case .open = self { return true }
        return false
    }
}

/// Preview metadata extracted from a Write tool's arguments for permission checks and Proposal cards.
public struct WriteOperationPreview: Hashable, Sendable {
    public var summary: String
    public var details: [ItemDetail]
    public var targetServiceID: String?
    public var targetSecondaryID: String?
    /// Values in the arguments that must not be guessed (e.g. email body, post text, new event time, labels).
    public var materialFields: [String]
    /// Human-readable target hints (e.g. recipient address, repo name, issue number) for message matching.
    public var targetHints: [String]

    public init(
        summary: String,
        details: [ItemDetail] = [],
        targetServiceID: String? = nil,
        targetSecondaryID: String? = nil,
        materialFields: [String] = [],
        targetHints: [String] = []
    ) {
        self.summary = summary
        self.details = details
        self.targetServiceID = targetServiceID
        self.targetSecondaryID = targetSecondaryID
        self.materialFields = materialFields
        self.targetHints = targetHints
    }
}

/// Metadata attached to a Write ``ChatTool`` so the engine's `beforeTool` hook can evaluate permission by message
/// and stage a ``WriteOperation`` into a Proposal when permission is not clear.
public struct WriteToolSpec: Sendable {
    public var service: WriteService
    public var kind: WriteKind
    /// Action verbs/phrases the user's message must name for direct execution (e.g. `"archive"`, `"mark read"`).
    public var actionVerbs: [String]
    /// Whether the Write composes free-form text/content that must be explicitly supplied by the user to run directly.
    public var requiresExplicitContent: Bool
    /// Builds a preview of what the Write will do from its raw tool arguments.
    public var preview: @Sendable ([String: String]) -> WriteOperationPreview
    /// A service-specific check of target and material values, replacing the generic one when set. It runs only
    /// once the message affirmatively names the action, and returns why the Write needs a Proposal, or `nil` to let
    /// it run at once.
    public var permission: (@Sendable (WritePermissionInput) -> String?)?
    /// Whether the Write records where it came from: when set, the engine adds the Turn's (or Run's Post's) Source
    /// entry id to a staged Write's arguments as ``WriteToolSpec/originArgument``, so a Confirm can link back to it.
    public var recordsOrigin: Bool

    /// The argument that carries the origin Source entry id of a Write whose spec ``recordsOrigin``.
    public static let originArgument = "origin_entry"

    public init(
        service: WriteService,
        kind: WriteKind,
        actionVerbs: [String],
        requiresExplicitContent: Bool = false,
        recordsOrigin: Bool = false,
        permission: (@Sendable (WritePermissionInput) -> String?)? = nil,
        preview: @escaping @Sendable ([String: String]) -> WriteOperationPreview
    ) {
        self.service = service
        self.kind = kind
        self.actionVerbs = actionVerbs
        self.requiresExplicitContent = requiresExplicitContent
        self.recordsOrigin = recordsOrigin
        self.permission = permission
        self.preview = preview
    }
}

/// What a service-specific ``WriteToolSpec/permission`` check sees: the Turn's message, the Write's arguments and
/// the Items read earlier in the Turn.
public struct WritePermissionInput: Sendable {
    public var userMessage: String
    public var arguments: [String: String]
    public var turnItems: [ItemPayload]

    public init(userMessage: String, arguments: [String: String], turnItems: [ItemPayload] = []) {
        self.userMessage = userMessage
        self.arguments = arguments
        self.turnItems = turnItems
    }
}
