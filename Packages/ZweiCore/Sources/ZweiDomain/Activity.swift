import Foundation

/// What kind of external call an ``ActivityCall`` represents. Holds no user or model content.
public enum CallKind: Hashable, Codable, Sendable {
    /// A Gemini model call on one of the three Gemini Brains.
    case gemini(brain: Brain)
    /// A call to this device's Private model, on the Private Brain (always at zero cost).
    case privateModel
    /// A Decision-1 Routing call (`gemini-decision-1`).
    case routing
    /// A connected service call (Gmail, Calendar, GitHub, X, Reminders), including Watch polls.
    case connector(service: String, operation: String)

    /// A model call on `brain`: a Gemini call, or a Private model call for the Private Brain.
    public static func model(_ brain: Brain) -> CallKind {
        brain.isGemini ? .gemini(brain: brain) : .privateModel
    }

    /// The Brain if this was a model call (Gemini or Private).
    public var brain: Brain? {
        switch self {
        case .gemini(let brain): brain
        case .privateModel: .private
        case .routing, .connector: nil
        }
    }

    /// The connector service name if this was a connector call (for example `"gmail"`, `"x"`, `"github"`, `"calendar"`).
    public var connectorService: String? {
        if case .connector(let service, _) = self { service } else { nil }
    }

    /// Human-readable label for the Activity list.
    public var displayTitle: String {
        switch self {
        case .gemini(let brain): brain.displayName
        case .privateModel: Brain.private.displayName
        case .routing: "Routing (Decision-1)"
        case .connector(let service, let operation): "\(service.capitalized) · \(operation)"
        }
    }
}

/// Which part of Zwei initiated a Call (used for Spend breakdown: Chat, Workflows, Writer, Routing).
public enum CallSource: Hashable, Codable, Sendable {
    case chat
    case workflow(id: String, name: String)
    case writer
    case routing
    case watch(workflowID: String, workflowName: String)

    /// The Spend breakdown bucket this call rolls up into.
    public var spendCategory: SpendCategory {
        switch self {
        case .chat: .chat
        case .workflow, .watch: .workflows
        case .writer: .writer
        case .routing: .routing
        }
    }

    /// The Workflow id, if this call was made by a Workflow Run or Watch poll.
    public var workflowID: String? {
        switch self {
        case .workflow(let id, _), .watch(let id, _): id
        case .chat, .writer, .routing: nil
        }
    }

    /// The Workflow name, if this call was made by a Workflow Run or Watch poll.
    public var workflowName: String? {
        switch self {
        case .workflow(_, let name), .watch(_, let name): name
        case .chat, .writer, .routing: nil
        }
    }

    /// Short human-readable label.
    public var displayName: String {
        switch self {
        case .chat: "Chat"
        case .workflow(_, let name): name
        case .writer: "Writer"
        case .routing: "Routing"
        case .watch(_, let name): "\(name) (Watch)"
        }
    }
}

/// Which Turn, Run or Watch a Call belonged to.
public enum CallReference: Hashable, Codable, Sendable {
    /// A Chat Turn, identified by its user message entry ID.
    case turn(EntryID)
    /// A Workflow Run, identified by its run ID.
    case run(String)
    /// A Watch poll, identified by its Workflow ID.
    case watch(String)

    public var turnID: EntryID? {
        if case .turn(let id) = self { id } else { nil }
    }

    public var runID: String? {
        if case .run(let id) = self { id } else { nil }
    }

    public var watchID: String? {
        if case .watch(let id) = self { id } else { nil }
    }
}

/// Whether a Call succeeded or failed (carrying only a short error category/code, never user or model content).
public enum CallOutcome: Hashable, Codable, Sendable {
    case succeeded
    case failed(reason: String)

    public var isFailure: Bool {
        if case .failed = self { true } else { false }
    }

    public var failureReason: String? {
        if case .failed(let reason) = self { reason } else { nil }
    }
}

/// One request Zwei made to Gemini or a connected service, recorded without any content:
/// Brain or service and operation, Turn/Run/Watch, tokens or quota, estimated cost, latency and outcome.
///
/// Activity is untouched by Forget because it holds no content.
public struct ActivityCall: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    /// When the call started (rounded to whole milliseconds).
    public let startedAt: Date
    public let device: DeviceID
    public let kind: CallKind
    public let source: CallSource
    public let reference: CallReference?
    /// Non-cached input tokens (Gemini/Routing calls).
    public let inputTokens: Int?
    /// Output tokens (Gemini/Routing calls).
    public let outputTokens: Int?
    /// Cached input tokens (Gemini/Routing calls).
    public let cachedTokens: Int?
    /// Service quota units consumed (for example X post reads).
    public let quotaCost: Int?
    /// Estimated cost in USD (tokens × list prices); 0 for free connector calls. Always an estimate.
    public let estimatedCostUSD: Double
    /// Call latency in milliseconds.
    public let latencyMs: Int
    public let outcome: CallOutcome

    public init(
        id: UUID = UUID(),
        startedAt: Date,
        device: DeviceID,
        kind: CallKind,
        source: CallSource,
        reference: CallReference? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        quotaCost: Int? = nil,
        estimatedCostUSD: Double = 0,
        latencyMs: Int = 0,
        outcome: CallOutcome = .succeeded
    ) {
        self.id = id
        self.startedAt = Date(timeIntervalSince1970: (startedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        self.device = device
        self.kind = kind
        self.source = source
        self.reference = reference
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.quotaCost = quotaCost
        self.estimatedCostUSD = estimatedCostUSD
        self.latencyMs = max(0, latencyMs)
        self.outcome = outcome
    }

    /// Total tokens across input, cached input and output, if any token counts were reported.
    public var totalTokens: Int? {
        guard inputTokens != nil || outputTokens != nil || cachedTokens != nil else { return nil }
        return (inputTokens ?? 0) + (outputTokens ?? 0) + (cachedTokens ?? 0)
    }

    /// Which monthly bucket this call aggregates into, or `nil` for connector calls.
    public var modelBucket: ModelBucket? {
        switch kind {
        case .gemini(let brain): ModelBucket(brain: brain)
        case .privateModel: .private
        case .routing: .routing
        case .connector: nil
        }
    }
}

/// Filter for the Activity list in Settings → Spend, and for "show calls" from a reply's Brain pop-up or a Run's Post.
public struct ActivityFilter: Hashable, Sendable {
    public var brain: Brain?
    public var connector: String?
    public var workflowID: String?
    public var failuresOnly: Bool
    public var turnID: EntryID?
    public var runID: String?

    public init(
        brain: Brain? = nil,
        connector: String? = nil,
        workflowID: String? = nil,
        failuresOnly: Bool = false,
        turnID: EntryID? = nil,
        runID: String? = nil
    ) {
        self.brain = brain
        self.connector = connector
        self.workflowID = workflowID
        self.failuresOnly = failuresOnly
        self.turnID = turnID
        self.runID = runID
    }

    public var isEmpty: Bool {
        brain == nil && connector == nil && workflowID == nil && !failuresOnly && turnID == nil && runID == nil
    }

    public func matches(_ call: ActivityCall) -> Bool {
        if let brain, call.kind.brain != brain { return false }
        if let connector, call.kind.connectorService?.lowercased() != connector.lowercased() { return false }
        if let workflowID, call.source.workflowID != workflowID { return false }
        if failuresOnly, !call.outcome.isFailure { return false }
        if let turnID, call.reference?.turnID != turnID { return false }
        if let runID, call.reference?.runID != runID { return false }
        return true
    }
}

/// Metadata for a Post in Source (`EntryKind.post`).
///
/// A Post with `workflowID == nil` is Zwei's notice about itself (for example nearing the monthly Budget, or AI Studio
/// stopping calls) and shows in the Chat with an accent rule.
public struct PostPayload: Hashable, Codable, Sendable {
    /// Why Zwei wrote a self-notice Post (nil for Workflow Run Posts).
    public enum NoticeKind: String, Hashable, Codable, Sendable {
        /// Estimated monthly Spend reached 80% of the Budget.
        case budgetWarning
        /// AI Studio stopped calls (HTTP 402 or persistent 429).
        case spendCapReached
    }

    /// Nil when the Post belongs to no Workflow (Zwei's notice about itself).
    public var workflowID: String?
    /// Display name of the originating Workflow, or `nil` for Zwei's own notices.
    public var workflowName: String?
    /// Notice kind for Zwei's self-notices.
    public var noticeKind: NoticeKind?
    /// Calendar month key (`YYYY-MM`) when deduplicated per month (such as the 80% Budget warning).
    public var monthKey: String?
    /// True for a failed Run Post (renders a red rule instead of the accent rule).
    public var isFailure: Bool
    /// Whether this Post currently belongs in the "Needs you" tray.
    public var needsAttention: Bool
    /// Run Posts only: the Run that wrote it (its Activity reference, `CallReference.run`).
    public var runID: String?
    /// Run Posts only: the Schedule time the Run covered.
    public var dueAt: Date?
    /// Run Posts only: the unacknowledged earlier Posts of the same Workflow this one folded in (now Superseded).
    public var supersedes: [EntryID]?
    /// Run Posts only: true when the Run happened well after its due time (the Mac was asleep or off).
    public var wasLate: Bool?
    /// Run Posts only: the claim attempt that wrote it. Tool calls of other attempts (Runs that died or failed) are
    /// not shown beside it.
    public var attempt: Int?
    /// Synced routing metadata: a phone Post already visible in front should not alert the Mac.
    public var suppressMacAlert: Bool?
    /// True when this Run created a Proposal, used for the Alert fallback.
    public var hasProposal: Bool?
    /// Run Posts only: how many Schedule times this late Run covers (§5.11); nil when it covers just its own.
    public var coveredDueTimes: Int?

    public init(
        workflowID: String? = nil,
        workflowName: String? = nil,
        noticeKind: NoticeKind? = nil,
        monthKey: String? = nil,
        isFailure: Bool = false,
        needsAttention: Bool = true,
        runID: String? = nil,
        dueAt: Date? = nil,
        supersedes: [EntryID]? = nil,
        wasLate: Bool? = nil,
        attempt: Int? = nil,
        coveredDueTimes: Int? = nil,
        hasProposal: Bool? = nil,
        suppressMacAlert: Bool? = nil
    ) {
        self.workflowID = workflowID
        self.workflowName = workflowName
        self.noticeKind = noticeKind
        self.monthKey = monthKey
        self.isFailure = isFailure
        self.needsAttention = needsAttention
        self.runID = runID
        self.dueAt = dueAt
        self.supersedes = supersedes
        self.wasLate = wasLate
        self.attempt = attempt
        self.coveredDueTimes = coveredDueTimes
        self.hasProposal = hasProposal
        self.suppressMacAlert = suppressMacAlert
    }

    /// True when this Post belongs to no Workflow (Zwei's notice about itself).
    public var isSelfNotice: Bool { workflowID == nil }
}
