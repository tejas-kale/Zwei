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
    private let latestReply: [EntryID: SourceEntry]
    private let itemsByToolCall: [EntryID: [SourceEntry]]

    /// - Parameter window: Source entries in Source order (oldest first).
    public init(_ window: [SourceEntry], calendar: Calendar = .current) {
        var latest: [EntryID: SourceEntry] = [:]
        var toolCallIDs: Set<EntryID> = []
        for entry in window {
            if entry.kind == .reply, let target = entry.target {
                latest[target] = entry
            } else if entry.kind == .toolCall {
                toolCallIDs.insert(entry.id)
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
        latestReply = latest
        itemsByToolCall = groupedItems
    }

    /// The reply that currently answers `message` in this window, if any.
    public func lastReply(to message: EntryID) -> SourceEntry? { latestReply[message] }

    /// The Item entries attached to `toolCall` in this window, in Source order.
    public func items(for toolCall: EntryID) -> [SourceEntry] { itemsByToolCall[toolCall] ?? [] }
}
