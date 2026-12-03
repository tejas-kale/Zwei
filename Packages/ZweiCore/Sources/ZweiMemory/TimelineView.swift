import Foundation
import ZweiDomain
import ZweiSource

/// Derived view: the dated events mentioned across Topic notes and Core, in chronological date order.
///
/// Always rebuilt by code from notes; neither the Writer nor you write it.
public struct TimelineView: Hashable, Sendable {
    /// One dated event extracted from a Topic note or Core.
    public struct Event: Hashable, Sendable {
        public let date: Date
        public let dateText: String
        public let noteID: String
        public let noteTitle: String
        public let summary: String
        public let citedEntries: [EntryID]

        public init(
            date: Date, dateText: String, noteID: String, noteTitle: String, summary: String,
            citedEntries: [EntryID] = []
        ) {
            self.date = date
            self.dateText = dateText
            self.noteID = noteID
            self.noteTitle = noteTitle
            self.summary = summary
            self.citedEntries = citedEntries
        }
    }

    /// Dated events across all notes, oldest first.
    public let events: [Event]

    public init(events: [Event] = []) {
        self.events = events
    }

    /// Rebuilds Timeline from all notes in `noteStore` (Core and Topic notes).
    public static func rebuild(from noteStore: any NoteStore) throws -> TimelineView {
        let notes = try noteStore.allNotes()
        guard !notes.isEmpty else { return TimelineView() }

        var events: [Event] = []
        for note in notes {
            for rawLine in note.body.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                guard let parsed = extractFirstDate(from: line) else { continue }
                let cited = LinksView.extractCitedEntryIDs(from: line)
                events.append(
                    Event(
                        date: parsed.date,
                        dateText: parsed.text,
                        noteID: note.id,
                        noteTitle: note.title,
                        summary: SourceRecall.trimSnippet(line, limit: 180),
                        citedEntries: cited
                    )
                )
            }
        }

        events.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            let titleCmp = lhs.noteTitle.localizedCaseInsensitiveCompare(rhs.noteTitle)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            return lhs.summary < rhs.summary
        }

        return TimelineView(events: events)
    }

    /// Renders Timeline for model-facing context.
    public func rendered() -> String {
        guard !events.isEmpty else { return "" }
        return events.map { event in
            "- \(event.dateText) (\(event.noteTitle)): \(event.summary)"
        }.joined(separator: "\n")
    }

    // MARK: Date extraction

    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private static let monthMap: [String: Int] = [
        "jan": 1, "january": 1,
        "feb": 2, "february": 2,
        "mar": 3, "march": 3,
        "apr": 4, "april": 4,
        "may": 5,
        "jun": 6, "june": 6,
        "jul": 7, "july": 7,
        "aug": 8, "august": 8,
        "sep": 9, "sept": 9, "september": 9,
        "oct": 10, "october": 10,
        "nov": 11, "november": 11,
        "dec": 12, "december": 12,
    ]

    static func extractFirstDate(from line: String) -> (date: Date, text: String)? {
        let nsLine = line as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)

        // 1. ISO date: YYYY-MM-DD, alone or opening an ISO time ("2026-12-07T09:00:00Z", as Item details give a
        //    Reminder's due date), which a closing word boundary would miss.
        if let regex = try? NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})-(\d{2})(?!\d)"#),
            let match = regex.firstMatch(in: line, range: fullRange),
            let year = Int(nsLine.substring(with: match.range(at: 1))),
            let month = Int(nsLine.substring(with: match.range(at: 2))),
            let day = Int(nsLine.substring(with: match.range(at: 3))),
            (1...12).contains(month), (1...31).contains(day),
            let date = makeUTCDate(year: year, month: month, day: day)
        {
            return (date, nsLine.substring(with: match.range))
        }

        // 2. Day Month Year: "15 March 2026" or "15 Mar 2026"
        if let regex = try? NSRegularExpression(
            pattern: #"\b(\d{1,2})\s+(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\s+(\d{4})\b"#,
            options: [.caseInsensitive]
        ),
            let match = regex.firstMatch(in: line, range: fullRange),
            let day = Int(nsLine.substring(with: match.range(at: 1))),
            let month = monthMap[nsLine.substring(with: match.range(at: 2)).lowercased()],
            let year = Int(nsLine.substring(with: match.range(at: 3))),
            (1...31).contains(day),
            let date = makeUTCDate(year: year, month: month, day: day)
        {
            return (date, nsLine.substring(with: match.range))
        }

        // 3. Month Day, Year: "March 15, 2026" or "Mar 15 2026"
        if let regex = try? NSRegularExpression(
            pattern: #"\b(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\s+(\d{1,2}),?\s+(\d{4})\b"#,
            options: [.caseInsensitive]
        ),
            let match = regex.firstMatch(in: line, range: fullRange),
            let month = monthMap[nsLine.substring(with: match.range(at: 1)).lowercased()],
            let day = Int(nsLine.substring(with: match.range(at: 2))),
            let year = Int(nsLine.substring(with: match.range(at: 3))),
            (1...31).contains(day),
            let date = makeUTCDate(year: year, month: month, day: day)
        {
            return (date, nsLine.substring(with: match.range))
        }

        // 4. Year-Month: YYYY-MM
        if let regex = try? NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})\b"#),
            let match = regex.firstMatch(in: line, range: fullRange),
            let year = Int(nsLine.substring(with: match.range(at: 1))),
            let month = Int(nsLine.substring(with: match.range(at: 2))),
            (1...12).contains(month),
            let date = makeUTCDate(year: year, month: month, day: 1)
        {
            return (date, nsLine.substring(with: match.range))
        }

        return nil
    }

    private static func makeUTCDate(year: Int, month: Int, day: Int) -> Date? {
        var components = DateComponents()
        components.calendar = utcCalendar
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = month
        components.day = day
        return utcCalendar.date(from: components)
    }
}

/// All three code-rebuilt derived views: Recent, Links and Timeline.
public struct MemoryDerivedViews: Hashable, Sendable {
    public let recent: RecentView
    public let links: LinksView
    public let timeline: TimelineView

    public init(recent: RecentView, links: LinksView, timeline: TimelineView) {
        self.recent = recent
        self.links = links
        self.timeline = timeline
    }

    /// Rebuilds Recent, Links and Timeline by code from `source` and `notes`.
    public static func rebuild(
        from source: SourceStore,
        notes noteStore: any NoteStore,
        recentEntryLimit: Int = 20,
        recentNoteLimit: Int = 10
    ) throws -> MemoryDerivedViews {
        let recent = try RecentView.rebuild(
            from: source, notes: noteStore, entryLimit: recentEntryLimit, noteLimit: recentNoteLimit)
        let links = try LinksView.rebuild(from: noteStore)
        let timeline = try TimelineView.rebuild(from: noteStore)
        return MemoryDerivedViews(recent: recent, links: links, timeline: timeline)
    }
}

/// Formats the silent "memory updated" Source entry appended after each Writer run (§3.8).
public enum MemoryUpdateFormatter {
    /// Formats Recent and the Topic notes list (title plus one line, most recently changed first), optionally
    /// including Core (for Core placement B).
    public static func format(
        recent: RecentView,
        topicNotes: [RecentView.NoteSummary],
        core: TopicNote? = nil,
        includeCore: Bool = false
    ) -> String {
        var sections: [String] = []
        if includeCore, let core, !core.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
        return sections.isEmpty ? "Memory updated." : sections.joined(separator: "\n\n")
    }
}
