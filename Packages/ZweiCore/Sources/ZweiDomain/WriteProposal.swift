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
    /// Undo is available for read state, labels, archive, calendar moves, bookmarks and every Reminders Write; never
    /// for sent mail or public posts/comments. Undoing a Reminders delete recreates the Reminder as a new one.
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
    public var account: String?

    public init(service: WriteService, serviceID: String, secondaryID: String? = nil, fingerprint: String, account: String? = nil) {
        self.service = service
        self.serviceID = serviceID
        self.secondaryID = secondaryID
        self.fingerprint = fingerprint
        self.account = account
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

/// A stricter rule for how the message must name a Write's target, for Writes whose target is an Item read in the
/// same Turn (a Reminder, say). With it, only that Item counts: target hints do not.
public struct WriteTargetNaming: Hashable, Sendable {
    /// The message must point at this Item more clearly than at any other Item of its kind read in the Turn (by the
    /// words of their titles it contains); otherwise the target is ambiguous and the Write becomes a Proposal that
    /// names the Item Zwei means.
    public var mustBeUnambiguous: Bool
    /// The label of an Item detail that says where the Item lives (for a Reminder, "List").
    public var scopeLabel: String?
    /// The values of that detail where a loose mention (one word of the title) is enough, such as the Zwei list.
    /// An Item elsewhere is changed at once only when the message names its whole title or the detail's value.
    public var looseScopeValues: [String]
    /// What the scope is called (for a Reminder, "list"). When set, the message names the scope only by naming it as
    /// one: "my Reminders list", "in Reminders", "on my Shopping list". A scope whose value is an everyday word (Apple's
    /// default list is called "Reminders") is not named merely because the message contains that word.
    public var scopeNoun: String?

    public init(
        mustBeUnambiguous: Bool = true,
        scopeLabel: String? = nil,
        looseScopeValues: [String] = [],
        scopeNoun: String? = nil
    ) {
        self.mustBeUnambiguous = mustBeUnambiguous
        self.scopeLabel = scopeLabel
        self.looseScopeValues = looseScopeValues
        self.scopeNoun = scopeNoun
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
    /// When set, the target must be the Item read in this Turn whose service ID is ``targetServiceID``, named by the
    /// message as this rule says.
    public var targetNaming: WriteTargetNaming?

    public init(
        summary: String,
        details: [ItemDetail] = [],
        targetServiceID: String? = nil,
        targetSecondaryID: String? = nil,
        materialFields: [String] = [],
        targetHints: [String] = [],
        targetNaming: WriteTargetNaming? = nil
    ) {
        self.summary = summary
        self.details = details
        self.targetServiceID = targetServiceID
        self.targetSecondaryID = targetSecondaryID
        self.materialFields = materialFields
        self.targetHints = targetHints
        self.targetNaming = targetNaming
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
    /// Fills in arguments the Write takes from its Turn rather than from the model, such as a Reminder's link back to
    /// where it came from. Applied before the Write runs and before a Proposal holds it, so Confirm and Undo see the
    /// same arguments. What it adds is never material: permission is checked on the model's own arguments.
    public var completeArguments: (@Sendable ([String: String], ToolContext) -> [String: String])?

    public init(
        service: WriteService,
        kind: WriteKind,
        actionVerbs: [String],
        requiresExplicitContent: Bool = false,
        preview: @escaping @Sendable ([String: String]) -> WriteOperationPreview
    ) {
        self.service = service
        self.kind = kind
        self.actionVerbs = actionVerbs
        self.requiresExplicitContent = requiresExplicitContent
        self.preview = preview
    }

    /// This spec, with ``completeArguments`` set.
    public func completingArguments(
        _ complete: @escaping @Sendable ([String: String], ToolContext) -> [String: String]
    ) -> WriteToolSpec {
        var spec = self
        spec.completeArguments = complete
        return spec
    }
}
