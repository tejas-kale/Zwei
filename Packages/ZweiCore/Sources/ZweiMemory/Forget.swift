import Foundation
import ZweiDomain
import ZweiSource

/// Where a Forget starts (§2.10): a Topic note, one of its lines, or a Source entry (from the Library's sources pane
/// or any entry in the Chat).
public enum ForgetTarget: Hashable, Sendable {
    case entry(EntryID)
    case line(noteID: String, lineIndex: Int)
    case note(String)
}

public enum ForgetError: Error, Hashable, Sendable, LocalizedError {
    /// Core has no "Forget this note"; forget its lines instead.
    case coreCannotBeForgotten
    case noteNotFound(String)
    case lineNotFound(noteID: String, lineIndex: Int)

    public var errorDescription: String? {
        switch self {
        case .coreCannotBeForgotten: "Core can't be forgotten as a whole; forget its lines instead."
        case .noteNotFound(let id): "No Topic note '\(id)'."
        case .lineNotFound(let id, let index): "Line \(index + 1) of '\(id)' no longer exists."
        }
    }
}

/// What a Forget will do, shown before you confirm: every Source entry it redacts and every line it removes,
/// grouped by note.
public struct ForgetPreview: Hashable, Sendable {
    /// The lines one note loses.
    public struct NoteChange: Hashable, Sendable, Identifiable {
        public let noteID: String
        public let title: String
        public let isCore: Bool
        /// The removed lines as the Library shows them (citations stripped).
        public let removedLines: [String]
        /// Whether the note is left with nothing but headings and so disappears. Never true for Core.
        public let disappears: Bool
        public var id: String { noteID }
    }

    public let target: ForgetTarget
    /// The whole Source entries redacted, in Source order.
    public let redactions: [SourceEntry]
    /// Items whose every stored version is wiped.
    public let items: [ItemReference]
    /// Notes that lose lines: Core first, then Topic notes by title.
    public let notes: [NoteChange]
    /// The exact line a line Forget removes, even when it cites nothing.
    let removedLine: RemovedLine?

    struct RemovedLine: Hashable, Sendable {
        let noteID: String
        let raw: String
    }

    /// Whether notes other than the one you started from lose lines (any note, when starting from an entry).
    public var affectsOtherNotes: Bool {
        notes.contains { change in
            switch target {
            case .entry: true
            case .line(let noteID, _), .note(let noteID): change.noteID != noteID
            }
        }
    }

    /// The warning the preview always shows.
    public var warning: String {
        var text = "Forget can't be undone."
        if affectsOtherNotes {
            let others = notes.filter { change in
                if case .line(let id, _) = target { return change.noteID != id }
                if case .note(let id) = target { return change.noteID != id }
                return true
            }
            text += " It also changes " + others.map(\.title).joined(separator: ", ") + "."
        }
        return text
    }
}

/// Forget (§2.10–2.11, ADR 0001): redacts whole Source entries and removes every line in any note or Core that
/// rests on them. A note left empty disappears; Core stays. It can't be undone.
public enum Forget {
    /// Works out what forgetting `target` would do, changing nothing.
    public static func preview(_ target: ForgetTarget, source: SourceStore, notes: any NoteStore) throws
        -> ForgetPreview
    {
        let allNotes = try notes.allNotes()
        var seeds: [EntryID] = []
        var removedLine: ForgetPreview.RemovedLine?
        switch target {
        case .entry(let id):
            seeds = [id]
        case .note(let id):
            guard id != TopicNote.coreID else { throw ForgetError.coreCannotBeForgotten }
            guard let note = allNotes.first(where: { $0.id == id }) else { throw ForgetError.noteNotFound(id) }
            guard !note.isCore else { throw ForgetError.coreCannotBeForgotten }
            seeds = LinksView.extractCitedEntryIDs(from: note.body)
        case .line(let id, let index):
            guard let note = allNotes.first(where: { $0.id == id }) else { throw ForgetError.noteNotFound(id) }
            let lines = Self.lines(of: note.body)
            guard lines.indices.contains(index) else { throw ForgetError.lineNotFound(noteID: id, lineIndex: index) }
            seeds = LinksView.extractCitedEntryIDs(from: lines[index])
            removedLine = ForgetPreview.RemovedLine(noteID: id, raw: lines[index])
        }

        let (redactions, items) = try closure(of: seeds, in: source)
        let redactedIDs = Set(redactions.map(\.id))
        var changes: [ForgetPreview.NoteChange] = []
        for note in allNotes {
            let forgettingNote: Bool = if case .note(note.id) = target { true } else { false }
            let lines = Self.lines(of: note.body)
            let removed = lines.filter { line in
                forgettingNote || (removedLine?.noteID == note.id && removedLine?.raw == line)
                    || Self.cites(line, anyOf: redactedIDs)
            }
            guard !removed.isEmpty, removed.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            else { continue }
            let kept = forgettingNote ? [] : Self.remove(lines: removed, from: lines)
            changes.append(
                ForgetPreview.NoteChange(
                    noteID: note.id, title: note.title, isCore: note.isCore,
                    removedLines: removed.map(NoteDocument.strippingCitations(from:)).filter { !$0.isEmpty },
                    disappears: !note.isCore && !Self.hasContent(kept)))
        }
        changes.sort { lhs, rhs in
            if lhs.isCore != rhs.isCore { return lhs.isCore }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return ForgetPreview(
            target: target, redactions: redactions, items: items, notes: changes, removedLine: removedLine)
    }

    /// Carries out `preview`: writes the dated Forgotten marker (which redacts Source here and, once synced, on every
    /// device), then removes the lines from the latest version of each note, deleting a Topic note left empty.
    /// Returns the marker.
    @discardableResult
    public static func confirm(_ preview: ForgetPreview, source: SourceStore, notes: MemoryNoteStore) async throws
        -> SourceEntry
    {
        let marker = try source.append(.forgotten(preview.redactions.map(\.id), items: preview.items))
        let redactedIDs = Set(preview.redactions.map(\.id))
        for change in preview.notes {
            let forgettingNote: Bool = if case .note(change.noteID) = preview.target { true } else { false }
            guard let current = try notes.allNotes().first(where: { $0.id == change.noteID }) else { continue }
            let prune: @Sendable (TopicNote) -> TopicNote = { note in
                let lines = Self.lines(of: note.body)
                let kept =
                    forgettingNote
                    ? []
                    : lines.filter { line in
                        !(preview.removedLine?.noteID == note.id && preview.removedLine?.raw == line)
                            && !Self.cites(line, anyOf: redactedIDs)
                    }
                return TopicNote(
                    id: note.id, title: note.title, body: kept.joined(separator: "\n"), updatedAt: Date(),
                    isCore: note.isCore)
            }
            let pruned = prune(current)
            if !pruned.isCore, !Self.hasContent(Self.lines(of: pruned.body)) {
                try await notes.delete(id: pruned.id)
            } else {
                try await notes.save(pruned) { server, _ in prune(server) }
            }
        }
        return marker
    }

    // MARK: Internals

    /// The entries `seeds` covers: each seed, every entry pointing back at one (its reply, tool calls, Items,
    /// Reactions), and every entry holding any version of an Item among them. Already-forgotten entries and markers
    /// are left out.
    private static func closure(of seeds: [EntryID], in source: SourceStore) throws -> ([SourceEntry], [ItemReference]) {
        var found: [EntryID: SourceEntry] = [:]
        var queue = seeds
        var items: [ItemReference] = []
        var allEntries: [SourceEntry]?
        while let id = queue.popLast() {
            guard found[id] == nil, let entry = try source.entry(id), !entry.isForgotten, entry.kind != .forgotten
            else { continue }
            found[id] = entry
            queue.append(contentsOf: try source.entries(targeting: id).map(\.id))
            if let item = entry.item {
                let reference = ItemReference(service: item.service, serviceID: item.serviceID)
                guard !items.contains(reference) else { continue }
                items.append(reference)
                if allEntries == nil { allEntries = try source.entries(after: nil) }
                for other in allEntries ?? []
                where other.item?.service == item.service && other.item?.serviceID == item.serviceID {
                    queue.append(other.id)
                }
            }
        }
        if let earliest = found.values.min(by: SourceEntry.ordered(_:before:)) {
            let itemIDs = found.values.flatMap { entry -> [String] in
                guard let item = entry.item else { return [] }
                return [entry.id.description, item.versionID.rawValue]
            }
            let entries = try allEntries ?? source.entries(after: earliest.id)
            for entry in entries where !entry.isForgotten {
                // Memory snapshots can include the entry in Recent or indirectly through a note summary.
                let isStaleSnapshot = entry.kind == .memoryUpdated && SourceEntry.ordered(earliest, before: entry)
                let copiesItem = entry.toolResults.contains { result in
                    itemIDs.contains { id in
                        result.text.contains("Item ID: \(id)") || result.text.contains("(ID: \(id))")
                    }
                }
                if isStaleSnapshot || copiesItem { found[entry.id] = entry }
            }
        }
        return (found.values.sorted(by: SourceEntry.ordered(_:before:)), items)
    }

    static func lines(of body: String) -> [String] {
        body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    private static func cites(_ line: String, anyOf ids: Set<EntryID>) -> Bool {
        LinksView.extractCitedEntryIDs(from: line).contains(where: ids.contains)
    }

    private static func remove(lines removed: [String], from lines: [String]) -> [String] {
        var remaining = removed
        return lines.filter { line in
            guard let index = remaining.firstIndex(of: line) else { return true }
            remaining.remove(at: index)
            return false
        }
    }

    /// Whether any line holds more than whitespace or a heading.
    private static func hasContent(_ lines: [String]) -> Bool {
        lines.contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }
    }
}
