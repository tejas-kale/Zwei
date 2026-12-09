import Foundation

/// The Chat as a view of Source: a window of entries, in Source order, folded and grouped by day.
///
/// Folding: entries that point at another are folded onto it rather than shown on their own. For now only Retry
/// needs it: a later reply to the same message replaces the earlier (stopped or failed) one. Reactions, Proposals
/// and hand edits fold here as they land.
public struct ChatTimeline: Hashable, Sendable {
    /// One day of the Chat, under its day separator.
    public struct Day: Hashable, Sendable, Identifiable {
        /// The start of the day, in the timeline's calendar.
        public let day: Date
        public var entries: [SourceEntry]
        public var id: Date { day }
    }

    /// The folded entries, in Source order.
    public let entries: [SourceEntry]
    public let days: [Day]
    /// The newest reply in this timeline, if any (its action row is always shown).
    public let newestReplyID: EntryID?
    private let latestReply: [EntryID: SourceEntry]
    private let toolCallsByTurn: [EntryID: [SourceEntry]]
    private let toolOutputsByTurn: [EntryID: [ToolResultRecord]]
    private let itemsByToolCall: [EntryID: [SourceEntry]]
    private let reactionsByTarget: [EntryID: [SourceEntry]]
    private let proposalStates: [EntryID: ProposalState]
    private let undoneWriteIDsByResult: [EntryID: Set<UUID>]
    private let postStates: [EntryID: PostState]

    /// - Parameter window: Source entries in Source order (oldest first).
    public init(_ window: [SourceEntry], calendar: Calendar = .current) {
        // Forget's redacted entries are not shown; their Forgotten marker stands in for them.
        // So are the tool calls of Run attempts that never posted.
        let window = RunLeftovers.removed(from: window.filter { !$0.isForgotten })
        var latest: [EntryID: SourceEntry] = [:]
        var toolCallIDs: Set<EntryID> = []
        var groupedOutputs: [EntryID: [ToolResultRecord]] = [:]
        var groupedReactions: [EntryID: [SourceEntry]] = [:]
        var proposalStateMap: [EntryID: ProposalState] = [:]
        var undoneByResult: [EntryID: Set<UUID>] = [:]
        var postStateMap: [EntryID: PostState] = [:]
        for entry in window {
            if entry.kind == .reply, let target = entry.target {
                latest[target] = entry
            } else if entry.kind == .toolCall {
                toolCallIDs.insert(entry.id)
            } else if entry.kind == .reaction, let target = entry.target {
                groupedReactions[target, default: []].append(entry)
            } else if entry.kind == .proposal {
                proposalStateMap[entry.id] = .open
                if let superseded = entry.proposal?.supersedes {
                    proposalStateMap[superseded] = .superseded(by: entry.id)
                }
            } else if entry.kind == .proposalConfirm, let target = entry.target {
                if case .open? = proposalStateMap[target] {
                    proposalStateMap[target] = .confirmed(by: entry.device, at: entry.writtenAt)
                } else if proposalStateMap[target] == nil {
                    proposalStateMap[target] = .confirmed(by: entry.device, at: entry.writtenAt)
                }
            } else if entry.kind == .proposalCancel, let target = entry.target {
                proposalStateMap[target] = .cancelled(by: entry.device, at: entry.writtenAt)
            } else if entry.kind == .writeResult,
                let proposalID = entry.writeResult?.proposalID ?? entry.target,
                let payload = entry.writeResult
            {
                if payload.allSucceeded {
                    proposalStateMap[proposalID] = .completed(resultEntry: entry)
                } else if payload.hasPartialFailure {
                    proposalStateMap[proposalID] = .partiallyFailed(resultEntry: entry)
                } else {
                    proposalStateMap[proposalID] = .failed(resultEntry: entry)
                }
            } else if entry.kind == .writeUndo, let target = entry.target {
                let ids = entry.writeResult?.results.filter(\.succeeded).map(\.id) ?? []
                undoneByResult[target, default: []].formUnion(ids)
            }
            if !entry.toolResults.isEmpty {
                let turn = entry.kind == .post ? entry.id : entry.target
                if let turn {
                    groupedOutputs[turn, default: []].append(contentsOf: entry.toolResults)
                }
            }
            if entry.kind == .post {
                for folded in entry.post?.supersedes ?? [] where postStateMap[folded] != .acknowledged {
                    postStateMap[folded] = .superseded(by: entry.id)
                }
            }
        }
        // Acknowledgements: a Reaction, a related message (`postAcknowledge`), or confirming the Post's Proposal.
        let proposalTargets = Dictionary(
            window.filter { $0.kind == .proposal }.compactMap { entry in entry.target.map { (entry.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        let postsByID = Dictionary(
            window.filter { $0.kind == .post }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in window {
            let acknowledged: EntryID? =
                switch entry.kind {
                case .reaction, .postAcknowledge: entry.target
                case .proposalConfirm: entry.target.flatMap { proposalTargets[$0] }
                default: nil
                }
            if let acknowledged, let post = postsByID[acknowledged] {
                postStateMap[post.id] = .acknowledged
                // Acknowledging a Post acknowledges every Post it superseded.
                for folded in post.post?.supersedes ?? [] { postStateMap[folded] = .acknowledged }
            }
        }
        var groupedItems: [EntryID: [SourceEntry]] = [:]
        for entry in window where entry.kind == .item {
            if let target = entry.target, toolCallIDs.contains(target) {
                groupedItems[target, default: []].append(entry)
            }
        }
        let folded = window.filter { entry in
            if entry.kind == .memoryUpdated || entry.kind == .aiStudioStopped || entry.kind == .aiStudioResumed {
                return false
            }
            if entry.kind == .reply, let target = entry.target {
                return latest[target]?.id == entry.id
            }
            if entry.kind == .item, let target = entry.target, toolCallIDs.contains(target) {
                return false
            }
            if entry.kind == .reaction, entry.target != nil {
                return false
            }
            if entry.kind == .proposalConfirm || entry.kind == .proposalCancel || entry.kind == .writeUndo {
                return false
            }
            if entry.kind == .workflowConfirm || entry.kind == .postAcknowledge {
                return false
            }
            return true
        }
        var days: [Day] = []
        var groupedToolCalls: [EntryID: [SourceEntry]] = [:]
        for entry in folded {
            if entry.kind == .toolCall, let turn = entry.target {
                groupedToolCalls[turn, default: []].append(entry)
            }
            let day = calendar.startOfDay(for: entry.writtenAt)
            if days.last?.day == day {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(Day(day: day, entries: [entry]))
            }
        }
        entries = folded
        self.days = days
        newestReplyID = folded.last(where: { $0.kind == .reply })?.id
        latestReply = latest
        toolCallsByTurn = groupedToolCalls
        toolOutputsByTurn = groupedOutputs
        itemsByToolCall = groupedItems
        reactionsByTarget = groupedReactions
        proposalStates = proposalStateMap
        undoneWriteIDsByResult = undoneByResult
        postStates = postStateMap
    }

    /// The reply that currently answers `message` in this window, if any.
    public func lastReply(to message: EntryID) -> SourceEntry? { latestReply[message] }

    /// The tool calls of a Turn in Source order.
    public func toolCalls(for turn: EntryID) -> [SourceEntry] { toolCallsByTurn[turn] ?? [] }

    /// Recorded outputs in Source order, including replies that a retry replaced in the Chat.
    public func toolOutputs(for turn: EntryID) -> [ToolResultRecord] { toolOutputsByTurn[turn] ?? [] }

    /// The Item entries attached to `toolCall` in this window, in Source order.
    public func items(for toolCall: EntryID) -> [SourceEntry] { itemsByToolCall[toolCall] ?? [] }

    /// The Reaction entries attached to `entry` in this window, in Source order.
    public func reactions(for entry: EntryID) -> [SourceEntry] { reactionsByTarget[entry] ?? [] }

    /// Distinct reaction emojis attached to `entry`, in order of first appearance.
    public func reactionEmojis(for entry: EntryID) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for reaction in reactions(for: entry) {
            let emoji = reaction.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !emoji.isEmpty, seen.insert(emoji).inserted else { continue }
            result.append(emoji)
        }
        return result
    }

    /// Whether `entry` is a Post nobody has acknowledged and no later Post has superseded.
    public func isUnacknowledgedPost(_ entry: SourceEntry) -> Bool {
        entry.kind == .post && postState(for: entry.id) == .unacknowledged
    }

    /// Whether the Post `postID` still needs you, as far as this window shows.
    public func postState(for postID: EntryID) -> PostState {
        postStates[postID] ?? .unacknowledged
    }

    /// Posts for the "Needs you" tray, oldest first: unacknowledged Run Posts, failed Runs and Zwei's notices.
    public var needsYouPosts: [SourceEntry] {
        entries.filter { isUnacknowledgedPost($0) && ($0.post?.needsAttention ?? true) }
    }

    /// The new Posts, oldest first: unacknowledged Posts written after the last message (from either device), or
    /// every unacknowledged Post when this timeline holds no message. The Chat opens at the first of them.
    public var newPosts: [SourceEntry] {
        let lastMessage = entries.lastIndex { $0.kind == .message }
        let afterLastMessage = lastMessage.map { entries[($0 + 1)...] } ?? entries[...]
        return afterLastMessage.filter(isUnacknowledgedPost)
    }

    /// The first of ``newPosts``, or nil when there is none.
    public var firstNewPostID: EntryID? { newPosts.first?.id }

    /// Unacknowledged Posts of one Workflow, oldest first: what its next Run folds in.
    public func unacknowledgedPosts(ofWorkflow workflowID: String) -> [SourceEntry] {
        entries.filter { isUnacknowledgedPost($0) && $0.post?.workflowID == workflowID }
    }

    /// Folded lifecycle state of the Proposal `proposalID`.
    public func proposalState(for proposalID: EntryID) -> ProposalState {
        proposalStates[proposalID] ?? .open
    }

    /// Open Proposals in this timeline, oldest first.
    public var openProposals: [SourceEntry] {
        entries.filter { $0.kind == .proposal && proposalState(for: $0.id).isOpen }
    }

    /// The newest open Proposal in this timeline, if any.
    public var latestOpenProposal: SourceEntry? {
        openProposals.last
    }

    /// Whether `writeID` in `resultEntryID` has already been undone.
    public func isUndone(writeID: UUID, in resultEntryID: EntryID) -> Bool {
        undoneWriteIDsByResult[resultEntryID]?.contains(writeID) ?? false
    }
}
