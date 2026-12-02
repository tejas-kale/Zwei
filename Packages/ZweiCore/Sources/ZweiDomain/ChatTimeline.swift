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
    private let itemsByToolCall: [EntryID: [SourceEntry]]
    private let reactionsByTarget: [EntryID: [SourceEntry]]

    /// - Parameter window: Source entries in Source order (oldest first).
    public init(_ window: [SourceEntry], calendar: Calendar = .current) {
        // Forget's redacted entries are not shown; their Forgotten marker stands in for them.
        let window = window.filter { !$0.isForgotten }
        var latest: [EntryID: SourceEntry] = [:]
        var toolCallIDs: Set<EntryID> = []
        var groupedReactions: [EntryID: [SourceEntry]] = [:]
        for entry in window {
            if entry.kind == .reply, let target = entry.target {
                latest[target] = entry
            } else if entry.kind == .toolCall {
                toolCallIDs.insert(entry.id)
            } else if entry.kind == .reaction, let target = entry.target {
                groupedReactions[target, default: []].append(entry)
            }
        }
        var groupedItems: [EntryID: [SourceEntry]] = [:]
        for entry in window where entry.kind == .item {
            if let target = entry.target, toolCallIDs.contains(target) {
                groupedItems[target, default: []].append(entry)
            }
        }
        let folded = window.filter { entry in
            if entry.kind == .memoryUpdated {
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
            return true
        }
        var days: [Day] = []
        for entry in folded {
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
        itemsByToolCall = groupedItems
        reactionsByTarget = groupedReactions
    }

    /// The reply that currently answers `message` in this window, if any.
    public func lastReply(to message: EntryID) -> SourceEntry? { latestReply[message] }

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

    /// Whether `entry` is a Post with no Reaction acknowledging it yet.
    public func isUnacknowledgedPost(_ entry: SourceEntry) -> Bool {
        entry.kind == .post && reactions(for: entry.id).isEmpty
    }
}
