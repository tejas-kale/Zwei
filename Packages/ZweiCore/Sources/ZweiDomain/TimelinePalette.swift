import Foundation

/// A parsed query from the Chat's "Search or go to date" palette (§8 Chat 7).
///
/// Supports free words (FTS5), dates in plain words ("14 sep", "yesterday", "last friday", ISO dates),
/// `brain:lite|hydrogen|neon`, and `from:"Workflow name"`, combined with AND.
public struct PaletteQuery: Hashable, Sendable {
    public var freeWords: [String]
    /// Start of the requested day, in the parsing calendar.
    public var date: Date?
    public var brain: Brain?
    public var workflowName: String?

    public init(freeWords: [String] = [], date: Date? = nil, brain: Brain? = nil, workflowName: String? = nil) {
        self.freeWords = freeWords
        self.date = date
        self.brain = brain
        self.workflowName = workflowName
    }

    public var isEmpty: Bool {
        freeWords.isEmpty && date == nil && brain == nil && workflowName == nil
    }

    /// A safe FTS5 query matching all `freeWords` with AND, or `nil` when there are no free words.
    public var ftsQuery: String? {
        let cleaned = freeWords
            .map { $0.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.map { "\"\($0)\"" }.joined(separator: " ")
    }

    /// Parses raw palette input into structured filters and free words.
    public static func parse(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> PaletteQuery {
        let tokens = tokenize(raw)
        var brain: Brain?
        var workflowName: String?
        var remaining: [Token] = []

        for token in tokens {
            if !token.isQuoted, let parsedBrain = parseBrain(token.value) {
                brain = parsedBrain
                continue
            }
            if !token.isQuoted, let parsedWorkflow = parseFrom(token.value) {
                workflowName = parsedWorkflow
                continue
            }
            remaining.append(token)
        }

        // Scan remaining unquoted tokens for a plain-word date expression (taking the first match).
        var matchedDate: Date?
        var freeWords: [String] = []
        var i = 0
        while i < remaining.count {
            if matchedDate == nil, !remaining[i].isQuoted {
                // Try 3-token date (e.g. "14 sep 2026" or "sep 14 2026")
                if i + 2 < remaining.count, !remaining[i + 1].isQuoted, !remaining[i + 2].isQuoted,
                    let date = parseDayMonthYear(
                        remaining[i].value, remaining[i + 1].value, remaining[i + 2].value, calendar: calendar)
                {
                    matchedDate = date
                    i += 3
                    continue
                }
                // Try 2-token date (e.g. "last friday", "14 sep", "sep 14")
                if i + 1 < remaining.count, !remaining[i + 1].isQuoted,
                    let date = parseTwoTokenDate(
                        remaining[i].value, remaining[i + 1].value, now: now, calendar: calendar)
                {
                    matchedDate = date
                    i += 2
                    continue
                }
                // Try 1-token date (e.g. "today", "yesterday", "2026-09-14")
                if let date = parseSingleTokenDate(remaining[i].value, now: now, calendar: calendar) {
                    matchedDate = date
                    i += 1
                    continue
                }
            }
            freeWords.append(remaining[i].value)
            i += 1
        }

        return PaletteQuery(freeWords: freeWords, date: matchedDate, brain: brain, workflowName: workflowName)
    }

    // MARK: Tokenisation

    private struct Token {
        var value: String
        var isQuoted: Bool
    }

    /// Splits input on whitespace while preserving `from:"Workflow name"` as a single token and keeping quoted phrases.
    private static func tokenize(_ raw: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuotes = false
        var tokenStartedWithQuote = false
        var hasContent = false

        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                if !inQuotes {
                    if !hasContent {
                        tokenStartedWithQuote = true
                        inQuotes = true
                        hasContent = true
                    } else if current.lowercased() == "from:" {
                        // Keep `from:"..."` attached as one token.
                        current.append(ch)
                        inQuotes = true
                    } else {
                        current.append(ch)
                    }
                } else {
                    if tokenStartedWithQuote {
                        inQuotes = false
                        if !current.isEmpty {
                            tokens.append(Token(value: current, isQuoted: true))
                        }
                        current = ""
                        tokenStartedWithQuote = false
                        hasContent = false
                    } else {
                        current.append(ch)
                        inQuotes = false
                    }
                }
            } else if ch.isWhitespace && !inQuotes {
                if hasContent {
                    tokens.append(Token(value: current, isQuoted: tokenStartedWithQuote))
                    current = ""
                    tokenStartedWithQuote = false
                    hasContent = false
                }
            } else {
                current.append(ch)
                hasContent = true
            }
            i += 1
        }
        if hasContent, !current.isEmpty {
            tokens.append(Token(value: current, isQuoted: tokenStartedWithQuote))
        }
        return tokens
    }

    private static func parseBrain(_ token: String) -> Brain? {
        let lower = token.lowercased()
        guard lower.hasPrefix("brain:") else { return nil }
        let name = String(lower.dropFirst("brain:".count))
        guard let brain = Brain(rawValue: name), brain.isGemini else { return nil }
        return brain
    }

    private static func parseFrom(_ token: String) -> String? {
        guard token.lowercased().hasPrefix("from:") else { return nil }
        var rest = String(token.dropFirst("from:".count))
        if rest.hasPrefix("\"") { rest.removeFirst() }
        if rest.hasSuffix("\"") { rest.removeLast() }
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Date parsing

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

    /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday).
    private static let weekdayMap: [String: Int] = [
        "sun": 1, "sunday": 1,
        "mon": 2, "monday": 2,
        "tue": 3, "tues": 3, "tuesday": 3,
        "wed": 4, "wednesday": 4,
        "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
        "fri": 6, "friday": 6,
        "sat": 7, "saturday": 7,
    ]

    private static func parseSingleTokenDate(_ token: String, now: Date, calendar: Calendar) -> Date? {
        let lower = token.lowercased()
        let today = calendar.startOfDay(for: now)
        if lower == "today" { return today }
        if lower == "yesterday" { return calendar.date(byAdding: .day, value: -1, to: today) }

        // ISO YYYY-MM-DD
        let parts = lower.split(separator: "-")
        if parts.count == 3, parts[0].count == 4,
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
            (1...12).contains(month), (1...31).contains(day),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
            calendar.component(.month, from: date) == month,
            calendar.component(.day, from: date) == day
        {
            return date
        }
        return nil
    }

    private static func parseTwoTokenDate(_ first: String, _ second: String, now: Date, calendar: Calendar) -> Date? {
        let f = first.lowercased()
        let s = second.lowercased()

        // "last friday", "last mon", etc.
        if f == "last", let targetWeekday = weekdayMap[s] {
            let today = calendar.startOfDay(for: now)
            let currentWeekday = calendar.component(.weekday, from: today)
            var delta = currentWeekday - targetWeekday
            if delta <= 0 { delta += 7 }
            return calendar.date(byAdding: .day, value: -delta, to: today)
        }

        // "14 sep" or "sep 14"
        if let dayNum = parseDayNumber(f), let month = monthMap[s] {
            return resolveMonthDay(month: month, day: dayNum, now: now, calendar: calendar)
        }
        if let month = monthMap[f], let dayNum = parseDayNumber(s) {
            return resolveMonthDay(month: month, day: dayNum, now: now, calendar: calendar)
        }
        return nil
    }

    private static func parseDayMonthYear(
        _ first: String, _ second: String, _ third: String, calendar: Calendar
    ) -> Date? {
        let f = first.lowercased()
        let s = second.lowercased()
        guard let year = Int(third), (1970...2100).contains(year) else { return nil }

        let dayNum: Int?
        let month: Int?
        if let d = parseDayNumber(f), let m = monthMap[s] {
            (dayNum, month) = (d, m)
        } else if let m = monthMap[f], let d = parseDayNumber(s) {
            (dayNum, month) = (d, m)
        } else {
            return nil
        }
        guard let dayNum, let month,
            let date = calendar.date(from: DateComponents(year: year, month: month, day: dayNum)),
            calendar.component(.month, from: date) == month,
            calendar.component(.day, from: date) == dayNum
        else { return nil }
        return date
    }

    private static func parseDayNumber(_ raw: String) -> Int? {
        var s = raw
        for suffix in ["st", "nd", "rd", "th"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        guard let num = Int(s), (1...31).contains(num) else { return nil }
        return num
    }

    /// Resolves a yearless month/day to the most recent occurrence on or before `now`.
    private static func resolveMonthDay(month: Int, day: Int, now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        let currentYear = calendar.component(.year, from: today)
        guard let candidate = calendar.date(from: DateComponents(year: currentYear, month: month, day: day)),
            calendar.component(.month, from: candidate) == month,
            calendar.component(.day, from: candidate) == day
        else { return nil }
        if candidate <= today {
            return candidate
        }
        return calendar.date(from: DateComponents(year: currentYear - 1, month: month, day: day))
    }
}

/// One search result returned by the palette.
public struct PaletteResult: Hashable, Sendable, Identifiable {
    public let entry: SourceEntry
    /// The day this result matched when a date filter was active, if any.
    public let matchedDay: Date?
    /// `true` when the requested date had no entries and this result comes from the nearest day with entries.
    public let isNearestDayFallback: Bool

    public var id: EntryID { entry.id }

    public init(entry: SourceEntry, matchedDay: Date? = nil, isNearestDayFallback: Bool = false) {
        self.entry = entry
        self.matchedDay = matchedDay
        self.isNearestDayFallback = isNearestDayFallback
    }
}

/// A live autocomplete suggestion shown in the palette as you type.
public struct PaletteSuggestion: Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let completion: String

    public init(title: String, subtitle: String, completion: String) {
        self.id = completion
        self.title = title
        self.subtitle = subtitle
        self.completion = completion
    }
}

/// Generates live suggestions for the Chat palette as the user types.
public enum PaletteSuggester {
    private static let weekdays = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]

    public static func suggestions(
        for input: String,
        knownWorkflows: [String] = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [PaletteSuggestion] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var items: [PaletteSuggestion] = [
                PaletteSuggestion(title: "yesterday", subtitle: "Jump to yesterday", completion: "yesterday"),
                PaletteSuggestion(title: "last friday", subtitle: "Jump to last Friday", completion: "last friday"),
            ]
            for brain in Brain.geminiBrains {
                items.append(
                    PaletteSuggestion(
                        title: "brain:\(brain.rawValue)",
                        subtitle: "Replies from \(brain.displayName)",
                        completion: "brain:\(brain.rawValue)"
                    ))
            }
            if knownWorkflows.isEmpty {
                items.append(
                    PaletteSuggestion(
                        title: #"from:"Workflow""#,
                        subtitle: "Posts from a Workflow",
                        completion: #"from:""#
                    ))
            } else {
                for workflow in knownWorkflows.prefix(3) {
                    items.append(
                        PaletteSuggestion(
                            title: #"from:"\#(workflow)""#,
                            subtitle: "Posts from \(workflow)",
                            completion: #"from:"\#(workflow)""#
                        ))
                }
            }
            return items
        }

        // Split off the trailing token (or trailing "last <prefix>" pair) to complete in place.
        let (prefix, trailing) = splitTrailingFragment(input)
        let lowerTrailing = trailing.lowercased()
        guard !lowerTrailing.isEmpty else { return [] }

        var results: [PaletteSuggestion] = []

        // 1. Brain filter suggestions (`br...`, `brain:`, `brain:l...`)
        if "brain:".hasPrefix(lowerTrailing) || lowerTrailing.hasPrefix("brain:") {
            let filter = lowerTrailing.hasPrefix("brain:")
                ? String(lowerTrailing.dropFirst("brain:".count))
                : ""
            for brain in Brain.geminiBrains where filter.isEmpty || brain.rawValue.hasPrefix(filter) {
                let token = "brain:\(brain.rawValue)"
                if token != lowerTrailing {
                    results.append(
                        PaletteSuggestion(
                            title: token,
                            subtitle: "Replies from \(brain.displayName)",
                            completion: join(prefix, token)
                        ))
                }
            }
        }

        // 2. Workflow filter suggestions (`fr...`, `from:`, `from:mor...`, `from:"mor...`)
        if "from:".hasPrefix(lowerTrailing) || lowerTrailing.hasPrefix("from:") {
            var filter = lowerTrailing.hasPrefix("from:")
                ? String(lowerTrailing.dropFirst("from:".count))
                : ""
            if filter.hasPrefix("\"") { filter.removeFirst() }
            if filter.hasSuffix("\"") { filter.removeLast() }

            if knownWorkflows.isEmpty {
                let token = #"from:""#
                if lowerTrailing != token {
                    results.append(
                        PaletteSuggestion(
                            title: #"from:"Workflow name""#,
                            subtitle: "Posts from a Workflow",
                            completion: join(prefix, token)
                        ))
                }
            } else {
                for workflow in knownWorkflows
                where filter.isEmpty || workflow.lowercased().contains(filter) {
                    let token = #"from:"\#(workflow)""#
                    results.append(
                        PaletteSuggestion(
                            title: token,
                            subtitle: "Posts from \(workflow)",
                            completion: join(prefix, token)
                        ))
                }
            }
        }

        // 3. Relative date suggestions (`today`, `yesterday`, `last <weekday>`)
        if "today".hasPrefix(lowerTrailing), lowerTrailing != "today" {
            results.append(
                PaletteSuggestion(title: "today", subtitle: "Jump to today", completion: join(prefix, "today")))
        }
        if "yesterday".hasPrefix(lowerTrailing), lowerTrailing != "yesterday" {
            results.append(
                PaletteSuggestion(
                    title: "yesterday", subtitle: "Jump to yesterday", completion: join(prefix, "yesterday")))
        }
        if lowerTrailing.hasPrefix("last ") {
            let dayPrefix = String(lowerTrailing.dropFirst("last ".count))
            for day in weekdays where dayPrefix.isEmpty || day.hasPrefix(dayPrefix) {
                let phrase = "last \(day)"
                if phrase != lowerTrailing {
                    results.append(
                        PaletteSuggestion(
                            title: phrase,
                            subtitle: "Jump to last \(day.capitalized)",
                            completion: join(prefix, phrase)
                        ))
                }
            }
        } else if "last".hasPrefix(lowerTrailing) {
            for day in ["friday", "monday"] {
                let phrase = "last \(day)"
                results.append(
                    PaletteSuggestion(
                        title: phrase,
                        subtitle: "Jump to last \(day.capitalized)",
                        completion: join(prefix, phrase)
                    ))
            }
        }

        return results
    }

    private static func splitTrailingFragment(_ input: String) -> (prefix: String, trailing: String) {
        if input.last?.isWhitespace == true {
            return (input.trimmingCharacters(in: .whitespaces), "")
        }
        // Check if input ends with `last <word>` (or `from:"<words>`).
        if let fromRange = input.range(of: #"from:"[^"]*$"#, options: [.regularExpression, .caseInsensitive]) {
            let prefix = String(input[..<fromRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            return (prefix, String(input[fromRange]))
        }
        let parts = input.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return ("", "") }
        if parts.count >= 2, parts[parts.count - 2].lowercased() == "last" {
            let prefix = parts.dropLast(2).joined(separator: " ")
            return (prefix, "\(parts[parts.count - 2]) \(parts[parts.count - 1])")
        }
        let prefix = parts.dropLast().joined(separator: " ")
        return (prefix, parts.last ?? "")
    }

    private static func join(_ prefix: String, _ token: String) -> String {
        prefix.isEmpty ? token : "\(prefix) \(token)"
    }
}
