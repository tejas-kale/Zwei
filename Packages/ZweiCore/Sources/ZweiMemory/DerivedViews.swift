import Foundation
import ZweiDomain
import ZweiSource

/// Derived view: the latest Source entries and the Topic notes changed most recently.
///
/// Always rebuilt by code from Source and notes; neither the Writer nor you write it.
public struct RecentView: Hashable, Sendable {
    /// One recent Source entry, summarised for the Reader.
    public struct EntrySummary: Hashable, Sendable {
        public let id: EntryID
        public let kind: EntryKind
        public let writtenAt: Date
        public let snippet: String

        public init(id: EntryID, kind: EntryKind, writtenAt: Date, snippet: String) {
            self.id = id
            self.kind = kind
            self.writtenAt = writtenAt
            self.snippet = snippet
        }
    }

    /// One Topic note, summarised for Recent and the Reader's notes list.
    public struct NoteSummary: Hashable, Sendable {
        public let id: String
        public let title: String
        public let updatedAt: Date
        public let summary: String

        public init(id: String, title: String, updatedAt: Date, summary: String) {
            self.id = id
            self.title = title
            self.updatedAt = updatedAt
            self.summary = summary
        }
    }

    /// The newest non-empty Source entries, newest first.
    public let entries: [EntrySummary]
    /// The most recently changed Topic notes (excluding Core), newest first.
    public let notes: [NoteSummary]

    public init(entries: [EntrySummary], notes: [NoteSummary]) {
        self.entries = entries
        self.notes = notes
    }

    /// Rebuilds Recent from `source` and `notes`.
    public static func rebuild(
        from source: SourceStore,
        notes noteStore: any NoteStore,
        entryLimit: Int = 20,
        noteLimit: Int = 10
    ) throws -> RecentView {
        let clampedEntries = max(0, entryLimit)
        let clampedNotes = max(0, noteLimit)

        let rawEntries = clampedEntries > 0 ? try source.newest(clampedEntries * 2) : []
        let entries = rawEntries
            .reversed()
            .filter { $0.kind != .memoryUpdated && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .prefix(clampedEntries)
            .map { entry in
                EntrySummary(
                    id: entry.id,
                    kind: entry.kind,
                    writtenAt: entry.writtenAt,
                    snippet: SourceRecall.trimSnippet(entry.text, limit: 160))
            }

        let sortedNotes = try noteStore.topicNotes()
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            .prefix(clampedNotes)
            .map { note in
                NoteSummary(id: note.id, title: note.title, updatedAt: note.updatedAt, summary: note.summary)
            }

        return RecentView(entries: Array(entries), notes: Array(sortedNotes))
    }

    /// Formats Recent for the Reader's prompt.
    public func rendered() -> String {
        var sections: [String] = []
        if !entries.isEmpty {
            let lines = entries.map { entry in
                "- [\(entry.id.description)] (\(SourceRecall.formatTimestamp(entry.writtenAt)), \(entry.kind.rawValue)): \(entry.snippet)"
            }
            sections.append("Recent Source entries:\n" + lines.joined(separator: "\n"))
        }
        if !notes.isEmpty {
            let lines = notes.map { note in
                let detail = note.summary.isEmpty ? "" : " — \(note.summary)"
                return "- \(note.title) (updated \(SourceRecall.formatTimestamp(note.updatedAt)))\(detail)"
            }
            sections.append("Recently updated Topic notes:\n" + lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }
}

/// Derived view: which Topic notes refer to which (`[[Note]]`), and which Source entries each note cites.
///
/// Rebuilt by code from Topic notes and Core.
public struct LinksView: Hashable, Sendable {
    /// Links for one Topic note.
    public struct NoteLinks: Hashable, Sendable {
        public let noteID: String
        public let title: String
        /// Outgoing `[[Note]]` references (note titles or unresolved names).
        public let outgoing: [String]
        /// Incoming backlinks (titles of notes that link to this note).
        public let incoming: [String]
        /// Source entry ids cited by this note.
        public let citedEntries: [EntryID]
    }

    /// Outgoing `[[Note]]` references by note id.
    public let outgoingNotes: [String: [String]]
    /// Incoming backlinks by note id (holding the referencing note's id).
    public let incomingNotes: [String: [String]]
    /// Cited Source entry ids by note id.
    public let citationsByNote: [String: [EntryID]]
    /// Referencing note ids by cited Source entry id.
    public let notesByCitation: [EntryID: [String]]
    /// Note titles by note id.
    public let titlesByID: [String: String]

    public init(
        outgoingNotes: [String: [String]] = [:],
        incomingNotes: [String: [String]] = [:],
        citationsByNote: [String: [EntryID]] = [:],
        notesByCitation: [EntryID: [String]] = [:],
        titlesByID: [String: String] = [:]
    ) {
        self.outgoingNotes = outgoingNotes
        self.incomingNotes = incomingNotes
        self.citationsByNote = citationsByNote
        self.notesByCitation = notesByCitation
        self.titlesByID = titlesByID
    }

    /// Rebuilds Links from all notes in `noteStore` (Core and Topic notes).
    public static func rebuild(from noteStore: any NoteStore) throws -> LinksView {
        let all = try noteStore.allNotes()
        guard !all.isEmpty else { return LinksView() }

        var titlesByID: [String: String] = [:]
        var lookupByKey: [String: String] = [:]
        for note in all {
            titlesByID[note.id] = note.title
            lookupByKey[InMemoryNoteStore.normalise(note.id)] = note.id
            lookupByKey[InMemoryNoteStore.normalise(note.title)] = note.id
        }

        var outgoingNotes: [String: [String]] = [:]
        var incomingNotes: [String: [String]] = [:]
        var citationsByNote: [String: [EntryID]] = [:]
        var notesByCitation: [EntryID: [String]] = [:]

        for note in all {
            let wikiTargets = extractWikiLinks(from: note.body)
            var resolvedOutgoing: [String] = []
            for rawTarget in wikiTargets {
                let key = InMemoryNoteStore.normalise(rawTarget)
                let targetID = lookupByKey[key]
                let display = targetID.flatMap { titlesByID[$0] } ?? rawTarget
                if !resolvedOutgoing.contains(display) {
                    resolvedOutgoing.append(display)
                }
                if let targetID, targetID != note.id {
                    if !(incomingNotes[targetID] ?? []).contains(note.id) {
                        incomingNotes[targetID, default: []].append(note.id)
                    }
                }
            }
            if !resolvedOutgoing.isEmpty { outgoingNotes[note.id] = resolvedOutgoing }

            let cited = extractCitedEntryIDs(from: note.body)
            if !cited.isEmpty {
                citationsByNote[note.id] = cited
                for entryID in cited {
                    if !(notesByCitation[entryID] ?? []).contains(note.id) {
                        notesByCitation[entryID, default: []].append(note.id)
                    }
                }
            }
        }

        return LinksView(
            outgoingNotes: outgoingNotes,
            incomingNotes: incomingNotes,
            citationsByNote: citationsByNote,
            notesByCitation: notesByCitation,
            titlesByID: titlesByID)
    }

    /// Returns the links for a note matched by id or title.
    public func links(forNote named: String) -> NoteLinks? {
        let query = InMemoryNoteStore.normalise(named)
        guard !query.isEmpty else { return nil }
        guard let pair = titlesByID.first(where: {
            InMemoryNoteStore.normalise($0.key) == query || InMemoryNoteStore.normalise($0.value) == query
        }) else {
            return nil
        }
        let id = pair.key
        let incoming = (incomingNotes[id] ?? []).compactMap { titlesByID[$0] ?? $0 }
        return NoteLinks(
            noteID: id,
            title: pair.value,
            outgoing: outgoingNotes[id] ?? [],
            incoming: incoming,
            citedEntries: citationsByNote[id] ?? [])
    }

    /// Returns the titles of notes that cite `entryID`.
    public func notesCiting(_ entryID: EntryID) -> [String] {
        (notesByCitation[entryID] ?? []).map { titlesByID[$0] ?? $0 }
    }

    /// Extracts `[[Target]]` wiki links in order of appearance, deduplicated case-insensitively.
    static func extractWikiLinks(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\[\[([^\[\]]+)\]\]"#) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen: Set<String> = []
        var results: [String] = []
        for match in matches {
            guard match.numberOfRanges > 1 else { continue }
            let raw = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let key = raw.lowercased()
            if !raw.isEmpty, seen.insert(key).inserted {
                results.append(raw)
            }
        }
        return results
    }

    /// Extracts standard UUIDs (Source entry citations) in order of appearance, deduplicated.
    public static func extractCitedEntryIDs(from text: String) -> [EntryID] {
        guard let regex = try? NSRegularExpression(
            pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
        ) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen: Set<EntryID> = []
        var results: [EntryID] = []
        for match in matches {
            let raw = nsText.substring(with: match.range)
            if let uuid = UUID(uuidString: raw) {
                let id = EntryID(uuid)
                if seen.insert(id).inserted { results.append(id) }
            }
        }
        return results
    }
}

/// What each Turn starts from: Core, Recent and the list of Topic notes.
public struct ReaderContext: Hashable, Sendable {
    public let core: TopicNote?
    public let recent: RecentView
    /// All Topic notes (excluding Core), most recently changed first.
    public let topicNotes: [RecentView.NoteSummary]

    public init(core: TopicNote?, recent: RecentView, topicNotes: [RecentView.NoteSummary]) {
        self.core = core
        self.recent = recent
        self.topicNotes = topicNotes
    }

    /// Builds the Reader's starting context from Source and notes.
    public static func build(
        from source: SourceStore,
        notes noteStore: any NoteStore,
        recentEntryLimit: Int = 20,
        recentNoteLimit: Int = 10
    ) throws -> ReaderContext {
        let core = try noteStore.core()
        let recent = try RecentView.rebuild(
            from: source, notes: noteStore, entryLimit: recentEntryLimit, noteLimit: recentNoteLimit)
        let topicNotes = try noteStore.topicNotes()
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            .map { note in
                RecentView.NoteSummary(
                    id: note.id, title: note.title, updatedAt: note.updatedAt, summary: note.summary)
            }
        return ReaderContext(core: core, recent: recent, topicNotes: topicNotes)
    }

    /// Formats Core, Recent and the Topic notes list for the Reader's prompt. Returns empty string when nothing exists.
    public func rendered() -> String {
        var sections: [String] = []
        if let core, !core.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("## Core\n\(core.body)")
        }
        let recentText = recent.rendered()
        if !recentText.isEmpty {
            sections.append("## Recent\n\(recentText)")
        }
        if !topicNotes.isEmpty {
            let lines = topicNotes.map { note in
                let detail = note.summary.isEmpty ? "" : " — \(note.summary)"
                return "- \(note.title)\(detail)"
            }
            sections.append("## Topic notes\n" + lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }
}
