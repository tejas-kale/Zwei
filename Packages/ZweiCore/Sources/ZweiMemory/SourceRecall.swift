import Foundation
import ZweiDomain
import ZweiSource

/// Errors thrown by Reader recall operations.
public enum RecallError: Error, Hashable, Sendable, LocalizedError {
    case emptyQuery
    case invalidRegex(String)

    public var errorDescription: String? {
        switch self {
        case .emptyQuery:
            "Search query must not be empty."
        case .invalidRegex(let detail):
            "Invalid regular expression: \(detail)"
        }
    }
}

/// One Source entry returned by FTS5 or regex recall, with a focused text snippet.
public struct SourceSearchHit: Hashable, Sendable {
    public let entry: SourceEntry
    public let snippet: String

    public init(entry: SourceEntry, snippet: String) {
        self.entry = entry
        self.snippet = snippet
    }
}

/// Reader recall over Source: FTS5 (BM25) search and GrepMem-style regex search. No embeddings.
public enum SourceRecall {
    /// Maximum snippet length in characters.
    public static let defaultSnippetLength = 200

    /// Searches Source with SQLite FTS5 (BM25 ranking, best match first) and returns entry ids and focused snippets.
    ///
    /// Raw FTS5 query syntax (such as `"boiler noise"` or `boiler OR radiator`) is passed straight through to
    /// ``SourceStore/search(_:limit:)``. If SQLite rejects the query's syntax (for example due to punctuation), the
    /// query is sanitised into quoted alphanumeric terms and retried so natural-language queries never fail.
    public static func search(
        _ query: String,
        in source: SourceStore,
        limit: Int = 20,
        snippetLength: Int = defaultSnippetLength
    ) throws -> [SourceSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RecallError.emptyQuery }
        let clampedLimit = max(1, min(limit, 100))

        let entries: [SourceEntry]
        do {
            entries = try source.search(trimmed, limit: clampedLimit)
        } catch SourceStore.Failure.sqlite {
            guard let sanitised = sanitiseFTS5Query(trimmed) else { return [] }
            entries = try source.search(sanitised, limit: clampedLimit)
        }

        let terms = extractSearchTerms(from: trimmed)
        return entries.map { entry in
            SourceSearchHit(
                entry: entry,
                snippet: makeSnippet(in: entry.text, matchingTerms: terms, maxLength: snippetLength))
        }
    }

    /// Scans Source entries (newest first) with a regular expression (GrepMem style), returning entry ids and
    /// snippets centred on the first match.
    ///
    /// Matching is case-insensitive by default; inline flags such as `(?-i)` override it.
    public static func regexSearch(
        _ pattern: String,
        in source: SourceStore,
        limit: Int = 20,
        caseSensitive: Bool = false,
        snippetLength: Int = defaultSnippetLength
    ) throws -> [SourceSearchHit] {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RecallError.emptyQuery }
        let clampedLimit = max(1, min(limit, 100))

        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: trimmed, options: options)
        } catch {
            throw RecallError.invalidRegex(error.localizedDescription)
        }

        let allEntries = try source.entries(after: nil)
        var hits: [SourceSearchHit] = []
        hits.reserveCapacity(min(clampedLimit, allEntries.count))

        for entry in allEntries.reversed() {
            let nsText = entry.text as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)
            guard let match = regex.firstMatch(in: entry.text, range: fullRange),
                let matchRange = Range(match.range, in: entry.text)
            else {
                continue
            }
            hits.append(
                SourceSearchHit(
                    entry: entry,
                    snippet: makeSnippet(in: entry.text, around: matchRange, maxLength: snippetLength)))
            if hits.count >= clampedLimit { break }
        }
        return hits
    }

    // MARK: Formatting & Snippets

    static func sanitiseFTS5Query(_ raw: String) -> String? {
        let tokens = extractSearchTerms(from: raw)
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " ")
    }

    static func extractSearchTerms(from query: String) -> [String] {
        let ignored: Set<String> = ["and", "or", "not", "near"]
        var terms: [String] = []
        var current = ""
        for scalar in query.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                if !ignored.contains(current.lowercased()) { terms.append(current) }
                current = ""
            }
        }
        if !current.isEmpty, !ignored.contains(current.lowercased()) { terms.append(current) }
        return terms
    }

    static func makeSnippet(in text: String, matchingTerms terms: [String], maxLength: Int) -> String {
        let collapsed = collapseWhitespace(text)
        guard collapsed.count > maxLength else { return collapsed }
        for term in terms {
            if let range = collapsed.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                return makeSnippet(in: collapsed, around: range, maxLength: maxLength)
            }
        }
        return trimSnippet(collapsed, limit: maxLength)
    }

    static func makeSnippet(in text: String, around range: Range<String.Index>, maxLength: Int) -> String {
        let collapsed = collapseWhitespace(text)
        guard collapsed.count > maxLength else { return collapsed }

        let matchedSubstring = String(text[range])
        let targetRange =
            collapsed.range(of: collapseWhitespace(matchedSubstring), options: [.caseInsensitive])
            ?? (collapsed.startIndex..<collapsed.startIndex)

        let matchOffset = collapsed.distance(from: collapsed.startIndex, to: targetRange.lowerBound)
        let matchLength = collapsed.distance(from: targetRange.lowerBound, to: targetRange.upperBound)
        let contextBefore = max(0, (maxLength - matchLength) / 2)
        let startOffset = max(0, min(matchOffset - contextBefore, collapsed.count - maxLength))
        let endOffset = min(collapsed.count, startOffset + maxLength)

        let startIndex = collapsed.index(collapsed.startIndex, offsetBy: startOffset)
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: endOffset)
        var slice = String(collapsed[startIndex..<endIndex]).trimmingCharacters(in: .whitespaces)
        if startOffset > 0 { slice = "…" + slice }
        if endOffset < collapsed.count { slice += "…" }
        return slice
    }

    static func trimSnippet(_ text: String, limit: Int) -> String {
        let collapsed = collapseWhitespace(text)
        guard collapsed.count > limit else { return collapsed }
        let prefix = collapsed.prefix(max(1, limit - 1)).trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
