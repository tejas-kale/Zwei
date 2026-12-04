import Foundation
import PiDurableKit
import Synchronization
import ZweiConnectors
import ZweiDomain
import ZweiMemory
import ZweiSource

/// Outcome of evaluating whether a user's message grants direct permission for a Write tool call.
public enum WritePermissionDecision: Hashable, Sendable {
    case allow
    case needsProposal(reason: String)
}

/// Evaluates whether the current Turn's user message names the action and target(s) and leaves nothing material to
/// guess. Never supports "always allow".
public enum WritePermissionEvaluator {
    public static func evaluate(
        userMessage: String,
        toolName: String,
        arguments: [String: String],
        spec: WriteToolSpec,
        turnItems: [ItemPayload] = []
    ) -> WritePermissionDecision {
        let normalizedMessage = normalize(userMessage)
        guard !normalizedMessage.isEmpty else {
            return .needsProposal(reason: "No user instruction for \(toolName)")
        }

        // Merely mentioning an action is not permission: questions, conditions, quoted examples and denials all
        // contain action words. Direct execution requires an affirmative request; uncertainty stays a Proposal.
        guard explicitlyRequestsAction(spec.actionVerbs, in: normalizedMessage) else {
            return .needsProposal(reason: "Action not affirmatively and unconditionally requested")
        }

        let preview = spec.preview(arguments)

        // 2. The user's message must identify the target (directly, via hints, or via an Item read in this Turn).
        let targetNamed = isTargetNamed(
            in: normalizedMessage,
            preview: preview,
            turnItems: turnItems
        )
        guard targetNamed else {
            return .needsProposal(reason: "Target not clearly named in message")
        }

        // 3. Nothing material left to guess.
        if spec.requiresExplicitContent {
            // For sent mail, public posts, comments: the drafted body/text must actually come from the user's message.
            guard !preview.materialFields.isEmpty else {
                return .needsProposal(reason: "Material content missing")
            }
            for field in preview.materialFields {
                let normField = normalize(field)
                guard !normField.isEmpty, normalizedMessage.contains(normField) else {
                    return .needsProposal(reason: "Content would be guessed by Zwei")
                }
            }
        } else if !preview.materialFields.isEmpty {
            // For moves, labels, creations: each material value (label name, new time, title) must be in the message.
            for field in preview.materialFields {
                guard isMaterialValuePresent(field, in: normalizedMessage) else {
                    return .needsProposal(reason: "Material parameter '\(field)' not specified in message")
                }
            }
        }

        return .allow
    }

    private static func isTargetNamed(
        in normalizedMessage: String,
        preview: WriteOperationPreview,
        turnItems: [ItemPayload]
    ) -> Bool {
        if let naming = preview.targetNaming {
            return isTargetNamed(
                in: normalizedMessage, by: naming, targetID: preview.targetServiceID, turnItems: turnItems)
        }

        // Direct match against target hints (e.g. message ID, recipient email, repo, #issue, event ID).
        for hint in preview.targetHints {
            let normHint = normalize(hint)
            if normHint.count >= 2 && containsPhrase(normHint, in: normalizedMessage) {
                return true
            }
        }

        // Match against an Item read during this Turn whose serviceID matches targetServiceID.
        if let targetID = preview.targetServiceID, !targetID.isEmpty {
            let matchedItems = turnItems.filter {
                $0.serviceID == targetID || targetID.hasSuffix("#\($0.serviceID)")
            }
            for item in matchedItems {
                if itemMatchesMessage(item, normalizedMessage: normalizedMessage) {
                    return true
                }
            }
        }

        return false
    }

    /// The stricter rule of ``WriteTargetNaming``: the target is the Item read in this Turn with `targetID`, the
    /// message contains words of its title, no other Item of its kind read in the Turn is matched as well, and an
    /// Item outside the loose scope is named by its whole title or its scope.
    private static func isTargetNamed(
        in normalizedMessage: String,
        by naming: WriteTargetNaming,
        targetID: String?,
        turnItems: [ItemPayload]
    ) -> Bool {
        guard let targetID, !targetID.isEmpty,
            let target = turnItems.last(where: { $0.serviceID == targetID })
        else { return false }
        let messageTokens = Set(significantTokens(of: normalizedMessage))
        func titleMatches(_ item: ItemPayload) -> Int {
            Set(significantTokens(of: normalize(item.title))).intersection(messageTokens).count
        }
        let targetMatches = titleMatches(target)
        guard targetMatches > 0 else { return false }

        if naming.mustBeUnambiguous {
            let others = turnItems.filter { $0.kind == target.kind && $0.serviceID != target.serviceID }
            if others.contains(where: { titleMatches($0) >= targetMatches }) { return false }
        }

        if let label = naming.scopeLabel {
            let scope = target.details.first { $0.label == label }?.value ?? ""
            let isLoose = naming.looseScopeValues.contains { normalize($0) == normalize(scope) }
            if !isLoose {
                let titleTokens = Set(significantTokens(of: normalize(target.title)))
                let wholeTitle = !titleTokens.isEmpty && titleTokens.isSubset(of: messageTokens)
                let scopeNamed = isScopeNamed(scope, noun: naming.scopeNoun, in: normalizedMessage)
                guard wholeTitle || scopeNamed else { return false }
            }
        }
        return true
    }

    /// Whether the message names `scope` (say a Reminders list). With a `noun`, only as one: "in Reminders",
    /// "my Reminders list", "on my Shopping list"; a bare "Reminders" or "from my reminders" is not naming the list.
    private static func isScopeNamed(_ scope: String, noun: String?, in normalizedMessage: String) -> Bool {
        let normalizedScope = normalize(scope)
        guard !normalizedScope.isEmpty else { return false }
        guard let noun, !normalize(noun).isEmpty else { return containsPhrase(normalizedScope, in: normalizedMessage) }
        let name = NSRegularExpression.escapedPattern(for: normalizedScope)
        let kind = NSRegularExpression.escapedPattern(for: normalize(noun))
        let pattern = "(?<![a-z0-9])(?:(?:in|on|from) \(name)|\(name) \(kind)s?)(?![a-z0-9])"
        return normalizedMessage.range(of: pattern, options: .regularExpression) != nil
    }

    private static func significantTokens(of normalized: String) -> [String] {
        tokens(from: normalized).filter { $0.count >= 3 && !stopWords.contains($0) }
    }

    private static func itemMatchesMessage(_ item: ItemPayload, normalizedMessage: String) -> Bool {
        var candidateStrings = [item.title, item.serviceID]
        if let subtitle = item.subtitle { candidateStrings.append(subtitle) }
        for detail in item.details where ["From", "To", "Organiser", "Author", "Title", "Repo"].contains(detail.label) {
            candidateStrings.append(detail.value)
        }
        let messageTokens = Set(tokens(from: normalizedMessage).filter { $0.count >= 3 && !stopWords.contains($0) })
        for candidate in candidateStrings {
            let candidateTokens = tokens(from: normalize(candidate)).filter { $0.count >= 3 && !stopWords.contains($0) }
            if candidateTokens.contains(where: { messageTokens.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func isMaterialValuePresent(_ value: String, in normalizedMessage: String) -> Bool {
        let normValue = normalize(value)
        if normValue.isEmpty { return true }
        if normalizedMessage.contains(normValue) { return true }
        // Support matching ISO-8601 times like "2026-12-04T15:00:00Z" against "15:00", "3pm", "3:00 pm", or "2026-12-04".
        if let timeToken = extractHourMinute(from: value) {
            if normalizedMessage.contains(timeToken.twentyFourHour) { return true }
            for alias in timeToken.twelveHourAliases {
                if normalizedMessage.contains(alias) { return true }
            }
        }
        return false
    }

    private static func extractHourMinute(from iso: String) -> (twentyFourHour: String, twelveHourAliases: [String])? {
        guard let tIndex = iso.firstIndex(of: "T") else { return nil }
        let afterT = iso[iso.index(after: tIndex)...]
        let parts = afterT.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1].prefix(2)) else { return nil }
        let hhmm = String(format: "%02d:%02d", hour, minute)
        let h12 = hour == 0 ? 12 : (hour > 12 ? hour - 12 : hour)
        let suffix = hour < 12 ? "am" : "pm"
        var aliases: [String] = []
        if minute == 0 {
            aliases.append("\(h12)\(suffix)")
            aliases.append("\(h12) \(suffix)")
            aliases.append("\(h12):00\(suffix)")
            aliases.append("\(h12):00 \(suffix)")
        } else {
            let mm = String(format: "%02d", minute)
            aliases.append("\(h12):\(mm)\(suffix)")
            aliases.append("\(h12):\(mm) \(suffix)")
        }
        return (hhmm, aliases)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func explicitlyRequestsAction(_ verbs: [String], in message: String) -> Bool {
        // Quoted material can be the content of an authorised email, but cannot itself authorise a tool call.
        let instruction = message.replacingOccurrences(of: "\"[^\"]*\"|`[^`]*`", with: "", options: .regularExpression)
        let blockers = ["not", "never", "don't", "dont", "do not", "cannot", "can't", "avoid",
                        "without", "unless", "if", "except", "maybe", "perhaps", "whether"]
        let polite = "(?:(?:can|could|will|would) you (?:please )?|i (?:want|need) you to |i'd like you to )?"
        return verbs.contains { verb in
            let action = NSRegularExpression.escapedPattern(for: normalize(verb))
            let pattern = "^(?:please )?\(polite)\(action)(?![a-z0-9])"
            guard let match = instruction.range(of: pattern, options: .regularExpression) else { return false }
            // An action can itself contain a negation, as in "mark as not done". Conditions and
            // negations outside the matched action still prevent an immediate Write.
            let remainder = String(instruction[match.upperBound...])
            return !blockers.contains { containsPhrase($0, in: remainder) }
        }
    }

    private static func containsPhrase(_ phrase: String, in normalizedText: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return normalizedText.range(of: pattern, options: .regularExpression) != nil
    }

    private static func tokens(from normalized: String) -> [String] {
        normalized.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "from", "with", "that", "this", "last", "email", "mail", "message",
        "event", "calendar", "post", "issue", "please", "com", "org", "net", "all", "my",
        "reminder", "reminders",
    ]
}

/// Classifies whether a user's reply plainly accepts the latest open Proposal (without conditions or revisions).
public enum ProposalReplyClassifier {
    private static let plainAcceptances: Set<String> = [
        "yes", "yep", "yeah", "yup", "ok", "okay", "sure", "confirm", "confirmed",
        "go ahead", "do it", "sounds good", "looks good", "lgtm", "ship it",
        "send it", "approved", "please", "please do", "go for it", "yes please",
    ]

    public static func isPlainAcceptance(_ text: String) -> Bool {
        let cleaned = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!,👍✅"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if plainAcceptances.contains(cleaned) {
            return true
        }
        // Allow short comma-separated combinations of plain acceptances, e.g. "Yes, go ahead!" or "Ok, do it".
        let parts = cleaned
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.count >= 2 && parts.count <= 3 && parts.allSatisfy { plainAcceptances.contains($0) }
    }
}

/// CloudKit optimistic-concurrency claim for a Proposal so only the first device to Confirm executes its Writes.
public struct ProposalClaim: Hashable, Sendable {
    public var proposalID: ZweiDomain.EntryID
    public var holder: DeviceID
    public var claimedAt: Date
    public var status: String
    public var changeTag: String?
    public var systemFields: Data?

    public init(
        proposalID: ZweiDomain.EntryID,
        holder: DeviceID,
        claimedAt: Date,
        status: String,
        changeTag: String? = nil,
        systemFields: Data? = nil
    ) {
        self.proposalID = proposalID
        self.holder = holder
        self.claimedAt = claimedAt
        self.status = status
        self.changeTag = changeTag
        self.systemFields = systemFields
    }
}

/// Manages claiming Proposals through CloudKit (`.ifServerRecordUnchanged`) across devices.
public struct ProposalClaimManager: Sendable {
    public static let recordType = "ProposalClaim"
    public let cloud: any MemoryCloudDatabase

    public init(cloud: any MemoryCloudDatabase) {
        self.cloud = cloud
    }

    public enum ClaimResult: Hashable, Sendable {
        case claimed(ProposalClaim)
        case alreadyClaimed(by: DeviceID, status: String)
    }

    public static func recordID(for proposalID: ZweiDomain.EntryID) -> String {
        "proposal-claim-\(proposalID.description)"
    }

    public func fetch(proposalID: ZweiDomain.EntryID) async throws -> ProposalClaim? {
        guard let record = try await cloud.fetch(
            recordType: Self.recordType,
            id: Self.recordID(for: proposalID)
        ) else {
            return nil
        }
        return Self.decode(record, proposalID: proposalID)
    }

    public func tryClaim(
        proposalID: ZweiDomain.EntryID,
        by device: DeviceID,
        at now: Date,
        allowRetryOnPartialFailure: Bool = false
    ) async throws -> ClaimResult {
        if let existing = try await fetch(proposalID: proposalID) {
            if allowRetryOnPartialFailure && existing.status == "partiallyFailed" {
                var updated = existing
                updated.holder = device
                updated.claimedAt = now
                updated.status = "claimed"
                do {
                    let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
                    if let decoded = Self.decode(saved, proposalID: proposalID) {
                        return .claimed(decoded)
                    }
                } catch MemoryCloudError.serverRecordChanged(let serverRecord) {
                    let holder = serverRecord.plain["holder"]?.string.map(DeviceID.init) ?? existing.holder
                    let status = serverRecord.plain["status"]?.string ?? "claimed"
                    return .alreadyClaimed(by: holder, status: status)
                }
            }
            return .alreadyClaimed(by: existing.holder, status: existing.status)
        }

        let desired = ProposalClaim(
            proposalID: proposalID,
            holder: device,
            claimedAt: now,
            status: "claimed"
        )
        do {
            let saved = try await cloud.saveIfUnchanged(Self.encode(desired))
            let decoded = Self.decode(saved, proposalID: proposalID) ?? desired
            return .claimed(decoded)
        } catch MemoryCloudError.serverRecordChanged(let serverRecord) {
            let holder = serverRecord.plain["holder"]?.string.map(DeviceID.init) ?? DeviceID("other-device")
            let status = serverRecord.plain["status"]?.string ?? "claimed"
            return .alreadyClaimed(by: holder, status: status)
        }
    }

    @discardableResult
    public func updateStatus(_ claim: ProposalClaim, status: String) async throws -> ProposalClaim {
        var updated = claim
        updated.status = status
        let saved = try await cloud.saveIfUnchanged(Self.encode(updated))
        return Self.decode(saved, proposalID: claim.proposalID) ?? updated
    }

    private static func encode(_ claim: ProposalClaim) -> MemoryCloudRecord {
        MemoryCloudRecord(
            recordType: recordType,
            id: recordID(for: claim.proposalID),
            changeTag: claim.changeTag,
            systemFields: claim.systemFields,
            plain: [
                "holder": .string(claim.holder.rawValue),
                "claimedAt": .date(claim.claimedAt),
                "status": .string(claim.status),
            ],
            encrypted: [:]
        )
    }

    private static func decode(_ record: MemoryCloudRecord, proposalID: ZweiDomain.EntryID) -> ProposalClaim? {
        guard record.recordType == recordType,
            let holderRaw = record.plain["holder"]?.string,
            let claimedAt = record.plain["claimedAt"]?.date,
            let status = record.plain["status"]?.string
        else { return nil }
        return ProposalClaim(
            proposalID: proposalID,
            holder: DeviceID(holderRaw),
            claimedAt: claimedAt,
            status: status,
            changeTag: record.changeTag,
            systemFields: record.systemFields
        )
    }
}

/// Outcome of ``TurnRunner/confirmProposal(_:)`` or ``TurnRunner/retryProposal(_:)``.
public enum ProposalConfirmOutcome: Hashable, Sendable {
    case completed(SourceEntry)
    case partiallyFailed(SourceEntry)
    case failed(SourceEntry)
    case targetChanged(freshProposal: SourceEntry)
    case alreadyClaimed(by: DeviceID)
    /// The other device has finished; its result has not reached this Source yet.
    case completedElsewhere(by: DeviceID)
}

/// Errors thrown by Proposal Confirm, Cancel, Retry and Undo operations.
public enum WriteError: Error, Hashable, Sendable, LocalizedError {
    case proposalNotFound
    case proposalNotOpen
    case nothingToRetry
    case undoUnavailable
    case undoExpired
    case alreadyUndone
    case noWriteRegistry

    public var errorDescription: String? {
        switch self {
        case .proposalNotFound: "Proposal not found."
        case .proposalNotOpen: "This Proposal is no longer open."
        case .nothingToRetry: "There are no failed Writes to retry."
        case .undoUnavailable: "Undo is not available for this Write."
        case .undoExpired: "The Undo window has expired."
        case .alreadyUndone: "This Write has already been undone."
        case .noWriteRegistry: "Write tools are not configured."
        }
    }
}

/// Coordinates per-Turn Write permission checks in PiDurableKit's `beforeTool` hook, staging deferred Writes into
/// a single Proposal per Turn and capturing direct Write execution outcomes.
final class TurnWriteCoordinator: Sendable {
    private struct TurnState {
        var turnID: SourceEntryID
        var userMessage: String
        var readItems: [ItemPayload] = []
        /// The same Items by Item ID, for a Write's ``WriteToolSpec/completeArguments``.
        var readItemsByID: [SourceEntryID: ItemPayload] = [:]
        var stagedWrites: [WriteOperation] = []
        var directResults: [WriteExecutionResult] = []
    }

    private let writeSpecs: [String: WriteToolSpec]
    private let registry: WriteToolRegistry?
    private let workflowGoogleAccount: String?
    private let state = Mutex<[ConversationID: TurnState]>([:])

    init(tools: [ChatTool], registry: WriteToolRegistry?, workflowGoogleAccount: String? = nil) {
        var specs: [String: WriteToolSpec] = [:]
        for tool in tools {
            if let spec = tool.writeSpec {
                specs[tool.name] = spec
            }
        }
        self.writeSpecs = specs
        self.registry = registry
        self.workflowGoogleAccount = workflowGoogleAccount
    }

    func beginTurn(conversation: ConversationID, turnID: SourceEntryID, userMessage: String) {
        state.withLock {
            $0[conversation] = TurnState(turnID: turnID, userMessage: userMessage)
        }
    }

    func recordReadItems(_ items: [(id: SourceEntryID, payload: ItemPayload)], in conversation: ConversationID) {
        guard !items.isEmpty else { return }
        state.withLock {
            $0[conversation]?.readItems.append(contentsOf: items.map(\.payload))
            for item in items { $0[conversation]?.readItemsByID[item.id] = item.payload }
        }
    }

    func recordDirectWriteResult(_ result: WriteExecutionResult, in conversation: ConversationID) {
        state.withLock {
            $0[conversation]?.directResults.append(result)
        }
    }

    func takeTurnWriteArtifacts(in conversation: ConversationID) -> (
        stagedWrites: [WriteOperation],
        directResults: [WriteExecutionResult]
    ) {
        state.withLock {
            guard let turn = $0.removeValue(forKey: conversation) else { return ([], []) }
            return (turn.stagedWrites, turn.directResults)
        }
    }

    /// PiDurableKit `Hook.beforeTool` implementation for Write tools.
    func beforeTool(_ call: ToolCall, context: HookContext) async -> ToolDecision {
        guard let spec = writeSpecs[call.name] else {
            return .allow
        }

        let arguments = Self.stringArguments(from: call.arguments)
        let account = arguments[GoogleReadTools.accountArgument]
        if let scope = workflowGoogleAccount,
           spec.service == .gmail || spec.service == .calendar,
           account?.caseInsensitiveCompare(scope) != .orderedSame {
            return .block("This Workflow uses Google account \(scope). Use that account for the proposed Write.")
        }
        do {
            try await registry?.validateGoogleAccount(service: spec.service, account: account)
        } catch {
            return .block(error.localizedDescription)
        }
        let (userMessage, readItems, alreadyStaging, toolContext) = state.withLock {
            s -> (String, [ItemPayload], Bool, ToolContext?) in
            guard let turn = s[context.conversationId] else { return ("", [], false, nil) }
            return (
                turn.userMessage, turn.readItems, !turn.stagedWrites.isEmpty,
                ToolContext(turn: turn.turnID, items: turn.readItemsByID)
            )
        }

        // All or nothing: once one Write waits for a Proposal, every later Write in the Turn joins it.
        let decision: WritePermissionDecision =
            alreadyStaging
            ? .needsProposal(reason: "An earlier Write in this Turn needs a Proposal")
            : WritePermissionEvaluator.evaluate(
                userMessage: userMessage,
                toolName: call.name,
                arguments: arguments,
                spec: spec,
                turnItems: readItems
            )

        switch decision {
        case .allow:
            return .allow
        case .needsProposal(let reason):
            // The Proposal holds the completed arguments (a Reminder's link back), so Confirm makes the same Write.
            let stagedArguments =
                toolContext.flatMap { turnContext in spec.completeArguments?(arguments, turnContext) } ?? arguments
            let preview = spec.preview(stagedArguments)
            let targetRef = await registry?.captureTargetReference(
                service: spec.service,
                serviceID: preview.targetServiceID,
                secondaryID: preview.targetSecondaryID,
                account: account
            )
            let operation = WriteOperation(
                service: spec.service,
                kind: spec.kind,
                toolName: call.name,
                arguments: stagedArguments,
                summary: preview.summary,
                details: preview.details,
                targetRef: targetRef
            )
            state.withLock {
                $0[context.conversationId]?.stagedWrites.append(operation)
            }
            return .block(
                "Deferred to Proposal (\(reason)). This Write has been added to the Turn's Proposal card for the user to Confirm, Cancel or revise. Do not retry the tool call; explain briefly what you are proposing."
            )
        }
    }

    private static func stringArguments(from object: JSONObject) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in object {
            if let str = value.stringValue {
                result[key] = str
            } else if let num = value.doubleValue {
                result[key] = num.rounded() == num ? String(Int(num)) : String(num)
            } else if let bool = value.boolValue {
                result[key] = bool ? "true" : "false"
            }
        }
        return result
    }
}
