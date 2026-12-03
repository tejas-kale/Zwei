import Foundation
import ZweiDomain

/// A parsed representation of a ``TopicNote`` (or Core) for the Library screen: structured lines, numbered citations,
/// `✎` hand-edit markers, `[[Note]]` links, header metadata, backlinks, and Core's size meter.
public struct NoteDocument: Hashable, Sendable {
    /// One inline segment of a line's display text.
    public enum InlineSegment: Hashable, Sendable {
        case text(String)
        case wikiLink(target: String, resolvedID: String?)
    }

    /// One citation attached to a line.
    public struct CitationRef: Hashable, Sendable, Identifiable {
        public let entryID: EntryID
        /// 1-based sequential citation number across the note; `nil` for a hand edit (shown as `✎`).
        public let number: Int?
        /// Whether this citation points to a `.handEdit` Source entry ("Your edit").
        public let isHandEdit: Bool

        public var id: EntryID { entryID }

        public init(entryID: EntryID, number: Int?, isHandEdit: Bool) {
            self.entryID = entryID
            self.number = number
            self.isHandEdit = isHandEdit
        }
    }

    /// One line in the note's Markdown body.
    public struct Line: Hashable, Sendable, Identifiable {
        /// 0-based line index in `note.body`.
        public let index: Int
        /// Raw Markdown line from `note.body`.
        public let raw: String
        /// Clean editable text with `[UUID]` citations stripped.
        public let editableText: String
        /// Inline segments (plain text and `[[Note]]` links) built from ``editableText``.
        public let segments: [InlineSegment]
        /// Citations on this line, in order of appearance.
        public let citations: [CitationRef]
        /// Whether this line is a Markdown heading (`# ...`).
        public let isHeading: Bool
        /// Heading level (`1...6`) when ``isHeading`` is true, otherwise `0`.
        public let headingLevel: Int
        /// Whether this line is a Markdown bullet item (`- ...` or `* ...`).
        public let isBullet: Bool
        /// Whether this line is empty or whitespace-only.
        public let isEmpty: Bool

        public var id: Int { index }

        /// Whether any citation on this line is a hand edit ("Your edit", shown as `✎`).
        public var isHandEdited: Bool {
            citations.contains(where: \.isHandEdit)
        }

        public init(
            index: Int,
            raw: String,
            editableText: String,
            segments: [InlineSegment],
            citations: [CitationRef],
            isHeading: Bool,
            headingLevel: Int,
            isBullet: Bool,
            isEmpty: Bool
        ) {
            self.index = index
            self.raw = raw
            self.editableText = editableText
            self.segments = segments
            self.citations = citations
            self.isHeading = isHeading
            self.headingLevel = headingLevel
            self.isBullet = isBullet
            self.isEmpty = isEmpty
        }
    }

    /// One incoming backlink from another Topic note (`[[This Note]]`).
    public struct Backlink: Hashable, Sendable, Identifiable {
        public let noteID: String
        public let title: String
        public var id: String { noteID }

        public init(noteID: String, title: String) {
            self.noteID = noteID
            self.title = title
        }
    }

    /// One Source entry that the note rests on, shown in the Library's Sources pane.
    public struct SourceReference: Hashable, Sendable, Identifiable {
        public let entryID: EntryID
        /// 1-based citation number, or `nil` for a `.handEdit` entry (shown as `✎`).
        public let number: Int?
        public let isHandEdit: Bool
        /// Resolved Source entry, if present in the local Source store.
        public let entry: SourceEntry?
        /// Human-readable label ("Your edit", "You", "Zwei", "Post", "Item", …).
        public let authorLabel: String

        public var id: EntryID { entryID }

        public init(
            entryID: EntryID,
            number: Int?,
            isHandEdit: Bool,
            entry: SourceEntry?,
            authorLabel: String
        ) {
            self.entryID = entryID
            self.number = number
            self.isHandEdit = isHandEdit
            self.entry = entry
            self.authorLabel = authorLabel
        }
    }

    public let note: TopicNote
    public let lines: [Line]
    /// Number of non-empty lines in the note (shown in sidebar and note header).
    public let contentLineCount: Int
    /// All unique Source entries cited by this note, in order of first appearance.
    public let sources: [SourceReference]
    /// Incoming backlinks from other notes (derived from ``LinksView``).
    public let backlinks: [Backlink]
    /// Core only: current character count of `note.body`.
    public let coreCharacterCount: Int?
    /// Core only: character limit (`TopicNote.coreCharacterLimit`, 2,000).
    public let coreCharacterLimit: Int?

    /// Whether "Forget this note" is allowed. Core has no "Forget this note" (§8 Library 3).
    public var canForget: Bool { !note.isCore }

    /// Fraction of Core's character limit used (`0.0...1.0`), or `nil` for non-Core notes.
    public var coreUsageFraction: Double? {
        guard let count = coreCharacterCount, let limit = coreCharacterLimit, limit > 0 else { return nil }
        return min(1.0, Double(count) / Double(limit))
    }

    /// Sources referenced by a specific line.
    public func sources(for line: Line) -> [SourceReference] {
        let wanted = Set(line.citations.map(\.entryID))
        return sources.filter { wanted.contains($0.entryID) }
    }

    /// Parses `note` into a ``NoteDocument``, numbering citations sequentially, marking `.handEdit` citations as `✎`,
    /// resolving `[[Note]]` links and backlinks from `links`.
    public static func parse(
        note: TopicNote,
        links: LinksView,
        resolveEntry: (EntryID) -> SourceEntry?
    ) -> NoteDocument {
        // Build case-insensitive note-name lookup for resolving [[Note]] wiki links.
        var noteIDByKey: [String: String] = [:]
        for (id, title) in links.titlesByID {
            noteIDByKey[InMemoryNoteStore.normalise(id)] = id
            noteIDByKey[InMemoryNoteStore.normalise(title)] = id
        }

        let rawLines = note.body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        var numberByEntryID: [EntryID: Int] = [:]
        var nextNumber = 1
        var sources: [SourceReference] = []
        var seenSourceIDs: Set<EntryID> = []
        var parsedLines: [Line] = []

        for (index, raw) in rawLines.enumerated() {
            let citedIDs = LinksView.extractCitedEntryIDs(from: raw)
            var lineCitations: [CitationRef] = []

            for entryID in citedIDs {
                let entry = resolveEntry(entryID)
                let isHandEdit = entry?.kind == .handEdit
                let number: Int?
                if isHandEdit {
                    number = nil
                } else if let existing = numberByEntryID[entryID] {
                    number = existing
                } else {
                    number = nextNumber
                    numberByEntryID[entryID] = nextNumber
                    nextNumber += 1
                }
                lineCitations.append(CitationRef(entryID: entryID, number: number, isHandEdit: isHandEdit))

                if seenSourceIDs.insert(entryID).inserted {
                    sources.append(
                        SourceReference(
                            entryID: entryID,
                            number: number,
                            isHandEdit: isHandEdit,
                            entry: entry,
                            authorLabel: Self.authorLabel(for: entry)
                        )
                    )
                }
            }

            let editableText = strippingCitations(from: raw)
            let trimmed = editableText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isEmpty = trimmed.isEmpty
            let headingLevel = Self.headingLevel(of: trimmed)
            let isHeading = headingLevel > 0
            let isBullet = !isHeading && (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* "))
            let segments = parseInlineSegments(from: editableText, noteIDByKey: noteIDByKey)

            parsedLines.append(
                Line(
                    index: index,
                    raw: raw,
                    editableText: editableText,
                    segments: segments,
                    citations: lineCitations,
                    isHeading: isHeading,
                    headingLevel: headingLevel,
                    isBullet: isBullet,
                    isEmpty: isEmpty
                )
            )
        }

        let backlinks: [Backlink] = (links.incomingNotes[note.id] ?? [])
            .map { id in Backlink(noteID: id, title: links.titlesByID[id] ?? id) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }

        let contentLineCount = parsedLines.filter { !$0.isEmpty }.count

        return NoteDocument(
            note: note,
            lines: parsedLines,
            contentLineCount: contentLineCount,
            sources: sources,
            backlinks: backlinks,
            coreCharacterCount: note.isCore ? note.body.count : nil,
            coreCharacterLimit: note.isCore ? TopicNote.coreCharacterLimit : nil
        )
    }

    /// Strips `[UUID]` (and bare UUID) citations from a line while preserving clean spacing and punctuation.
    /// A run of citations such as `[a], [b]`, `[a, b]` or `[a][b]` is removed as one, separators included, so it
    /// leaves no stray `,` behind.
    public static func strippingCitations(from line: String) -> String {
        let uuid = #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
        let pattern = #"\s*\[?"# + uuid + #"(?:\]?\s*[,;]?\s*\[?"# + uuid + #")*\]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return line }
        let range = NSRange(location: 0, length: (line as NSString).length)
        var cleaned = regex.stringByReplacingMatches(in: line, range: range, withTemplate: "")
        // Collapse any double spaces left behind without disturbing leading indentation.
        while cleaned.contains("  ") {
            let leadingSpaces = cleaned.prefix { $0 == " " }
            let rest = String(cleaned.dropFirst(leadingSpaces.count)).replacingOccurrences(of: "  ", with: " ")
            cleaned = String(leadingSpaces) + rest
            if !rest.contains("  ") { break }
        }
        // Remove space before trailing punctuation left by stripping citations (e.g. "Berlin .").
        cleaned = cleaned.replacingOccurrences(of: " .", with: ".")
        cleaned = cleaned.replacingOccurrences(of: " ,", with: ",")
        cleaned = cleaned.replacingOccurrences(of: " ;", with: ";")
        return cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }

    /// Splits text into plain text and `[[Note]]` wiki-link segments.
    public static func parseInlineSegments(
        from text: String,
        noteIDByKey: [String: String]
    ) -> [InlineSegment] {
        guard let regex = try? NSRegularExpression(pattern: #"\[\[([^\[\]]+)\]\]"#) else {
            return text.isEmpty ? [] : [.text(text)]
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else {
            return text.isEmpty ? [] : [.text(text)]
        }

        var segments: [InlineSegment] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let prefix = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                if !prefix.isEmpty { segments.append(.text(prefix)) }
            }
            let rawTarget = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedID = noteIDByKey[InMemoryNoteStore.normalise(rawTarget)]
            segments.append(.wikiLink(target: rawTarget, resolvedID: resolvedID))
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor)
            if !tail.isEmpty { segments.append(.text(tail)) }
        }
        return segments
    }

    private static func headingLevel(of trimmed: String) -> Int {
        var count = 0
        for ch in trimmed {
            if ch == "#" {
                count += 1
            } else if ch == " ", count > 0, count <= 6 {
                return count
            } else {
                return 0
            }
        }
        return 0
    }

    private static func authorLabel(for entry: SourceEntry?) -> String {
        guard let entry else { return "Source entry" }
        switch entry.kind {
        case .handEdit: return "Your edit"
        case .message: return "You"
        case .reply: return "Zwei"
        case .post: return entry.workflowName ?? "Post"
        case .item: return "Item"
        case .toolCall: return entry.toolCall?.toolName ?? "Tool call"
        case .reaction: return "Reaction"
        default: return entry.kind.rawValue
        }
    }
}

extension TopicNote {
    /// Number of non-empty lines in this note's body, shown in the Library sidebar and note header.
    public var contentLineCount: Int {
        body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count
    }
}
