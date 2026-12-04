import Foundation
import ZweiDomain

/// A loaded window of Source centred on a jumped-to entry.
public struct SourceWindow: Hashable, Sendable {
    public let entries: [SourceEntry]
    public let hasOlder: Bool
    public let hasNewer: Bool

    public init(entries: [SourceEntry], hasOlder: Bool, hasNewer: Bool) {
        self.entries = entries
        self.hasOlder = hasOlder
        self.hasNewer = hasNewer
    }
}

extension SourceStore {
    /// Up to `limit` entries strictly after `entry`, oldest first. Empty when `entry` is unknown or the newest.
    public func page(after entry: EntryID, limit: Int) throws -> [SourceEntry] {
        try read(
            """
            SELECT body FROM source_entries
            WHERE (written_ms, device, id) > (SELECT written_ms, device, id FROM source_entries WHERE id = ?)
            ORDER BY written_ms, device, id LIMIT ?
            """, [.text(entry.description), .int(Int64(limit))])
    }

    /// The newest `limit` entries for the Chat, oldest first, reaching further back when needed so that no Item is
    /// loaded without the tool call it belongs to (see ``includingToolCalls(_:)``).
    public func newestChatPage(_ limit: Int) throws -> [SourceEntry] {
        try includingToolCalls(newest(limit))
    }

    /// Up to `limit` entries just before `entry` for the Chat, oldest first, reaching further back when needed so
    /// that no Item is loaded without the tool call it belongs to (see ``includingToolCalls(_:)``).
    public func chatPage(before entry: EntryID, limit: Int) throws -> [SourceEntry] {
        try includingToolCalls(page(before: entry, limit: limit))
    }

    /// Extends `page` (oldest first) back to the oldest tool call that one of its Items belongs to. A tool call is
    /// written before all its Items, so a page boundary can fall among them; without this the Chat would show each
    /// cut-off Item as a card of its own.
    func includingToolCalls(_ page: [SourceEntry]) throws -> [SourceEntry] {
        var page = page
        while let first = page.first {
            let loaded = Set(page.map(\.id))
            let missing = Set(page.compactMap { $0.kind == .item ? $0.target : nil }).subtracting(loaded)
            let calls = try missing.compactMap { try entry($0) }
            guard let oldest = calls.min(by: SourceEntry.ordered(_:before:)),
                SourceEntry.ordered(oldest, before: first)
            else { break }
            let gap = try read(
                """
                SELECT body FROM source_entries
                WHERE (written_ms, device, id) >= (SELECT written_ms, device, id FROM source_entries WHERE id = ?)
                  AND (written_ms, device, id) < (SELECT written_ms, device, id FROM source_entries WHERE id = ?)
                ORDER BY written_ms, device, id
                """, [.text(oldest.id.description), .text(first.id.description)])
            guard !gap.isEmpty else { break }
            page = gap + page
        }
        return page
    }

    /// Loads a window of Source centred on `target`: up to `before` entries before it, `target` itself, and up to
    /// `after` entries after it, plus any Reaction entries targeting entries in that window so late reactions still
    /// fold onto their targets.
    public func window(around target: EntryID, before: Int = 50, after: Int = 50) throws -> SourceWindow {
        guard let anchor = try entry(target) else {
            return SourceWindow(entries: [], hasOlder: false, hasNewer: false)
        }
        let older = try includingToolCalls(page(before: target, limit: before) + [anchor])
        let newer = try page(after: target, limit: after)
        var combined = older + newer

        let firstID = combined.first!.id
        let lastID = combined.last!.id
        let hasOlder = try !page(before: firstID, limit: 1).isEmpty
        let hasNewer = try !page(after: lastID, limit: 1).isEmpty

        // Pull in any reactions targeting entries in this window that landed later (outside the time slice).
        let windowIDs = Set(combined.map(\.id))
        let reactions = try reactions(targeting: Array(windowIDs))
        for reaction in reactions where !windowIDs.contains(reaction.id) {
            combined.append(reaction)
        }
        combined.sort(by: SourceEntry.ordered(_:before:))
        return SourceWindow(entries: combined, hasOlder: hasOlder, hasNewer: hasNewer)
    }

    /// All Reaction entries targeting any of `targets`, oldest first.
    public func reactions(targeting targets: [EntryID]) throws -> [SourceEntry] {
        guard !targets.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: targets.count).joined(separator: ", ")
        var bindings: [Connection.Value] = [.text(EntryKind.reaction.rawValue)]
        bindings.append(contentsOf: targets.map { .text($0.description) })
        return try read(
            """
            SELECT body FROM source_entries
            WHERE kind = ? AND target IN (\(placeholders))
            ORDER BY written_ms, device, id
            """, bindings)
    }

    /// Every entry of the given kinds, in Source order (for example Workflow drafts and confirms, which
    /// ``WorkflowCatalog`` folds, or Posts with what acknowledges them).
    public func entries(ofKinds kinds: [EntryKind]) throws -> [SourceEntry] {
        guard !kinds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: kinds.count).joined(separator: ", ")
        return try read(
            "SELECT body FROM source_entries WHERE kind IN (\(placeholders)) ORDER BY written_ms, device, id",
            kinds.map { .text($0.rawValue) })
    }

    /// Distinct Workflow names that appear on stored Posts, sorted alphabetically, for palette `from:"..."` suggestions.
    public func knownWorkflowNames() throws -> [String] {
        let posts = try read(
            "SELECT body FROM source_entries WHERE kind = ? ORDER BY written_ms DESC",
            [.text(EntryKind.post.rawValue)])
        var seen: Set<String> = []
        var names: [String] = []
        for post in posts {
            if let name = post.workflowName?.trimmingCharacters(in: .whitespacesAndNewlines),
                !name.isEmpty,
                seen.insert(name.lowercased()).inserted
            {
                names.append(name)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Searches Source for the Chat's palette (§8 Chat 7): combines FTS5 free words, `brain:`, `from:`, and plain-word
    /// dates (resolving to the nearest day with matching entries when the requested day has none) with AND.
    public func searchPalette(
        _ query: PaletteQuery,
        limit: Int = 30,
        calendar: Calendar = .current
    ) throws -> [PaletteResult] {
        guard !query.isEmpty else { return [] }

        // 1. Fetch candidate entries: via FTS5 when free words are present, otherwise all entries newest-first.
        let candidates: [SourceEntry]
        if let fts = query.ftsQuery {
            candidates = try search(fts, limit: max(limit * 8, 400))
        } else {
            candidates = try read("SELECT body FROM source_entries ORDER BY written_ms DESC, device DESC, id DESC", [])
        }

        // 2. Apply structured filters (AND). Reactions fold onto targets rather than being standalone jump hits.
        let filtered = candidates.filter { entry in
            guard entry.kind != .reaction else { return false }
            if let brain = query.brain {
                guard entry.author?.brain == brain else { return false }
            }
            if let workflow = query.workflowName {
                guard let name = entry.workflowName,
                    name.localizedCaseInsensitiveContains(workflow)
                else { return false }
            }
            return true
        }

        guard !filtered.isEmpty else { return [] }

        // 3. Apply date filter: exact day if present, otherwise nearest day with matching entries.
        if let targetDate = query.date {
            let targetDay = calendar.startOfDay(for: targetDate)
            var byDay: [Date: [SourceEntry]] = [:]
            for entry in filtered {
                let day = calendar.startOfDay(for: entry.writtenAt)
                byDay[day, default: []].append(entry)
            }
            guard let bestDay = byDay.keys.min(by: { lhs, rhs in
                let dL = abs(lhs.timeIntervalSince(targetDay))
                let dR = abs(rhs.timeIntervalSince(targetDay))
                if dL != dR { return dL < dR }
                return lhs < rhs
            }) else { return [] }

            let isFallback = bestDay != targetDay
            let dayEntries = (byDay[bestDay] ?? []).sorted(by: SourceEntry.ordered(_:before:))
            return dayEntries.prefix(limit).map {
                PaletteResult(entry: $0, matchedDay: bestDay, isNearestDayFallback: isFallback)
            }
        }

        return filtered.prefix(limit).map { PaletteResult(entry: $0) }
    }
}
