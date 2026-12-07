import Foundation
import ZweiDomain
import ZweiMemory

enum MarkdownFormatting {
    enum Block: Hashable {
        case text(String)
        case heading(level: Int, text: String)
        case code(language: String?, content: String)
        case quote(String)
        case thematicBreak
    }

    static func sourcePreview(_ entry: SourceEntry) -> AttributedString {
        guard entry.kind == .reply || entry.kind == .post else { return AttributedString(entry.text) }
        let markdown = entry.text
            .components(separatedBy: .newlines)
            .map { line in
                let stripped = parseBlockquotePrefix(line).content
                return normalizeBullet(stripped)
            }
            .joined(separator: "\n")
        return inlineContent(markdown)
    }

    static func inlineContent(_ raw: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    struct SearchSource {
        let title: String
        let url: URL

        var needsGitHubDestination: Bool {
            ["github", "github.com", "www.github.com"].contains(title.lowercased())
                && GoogleSourceRedirects.isGroundingURL(url)
        }
    }

    static func googleSearchOutput(_ text: String) -> (body: String, sources: [SearchSource])? {
        guard let footer = text.range(of: "\n\nSources:\n", options: .backwards) else { return nil }
        let lines = text[footer.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
        let sources = lines.compactMap { line -> SearchSource? in
            guard line.hasPrefix("- "), let separator = line.range(of: ": ", options: .backwards),
                let url = URL(string: String(line[separator.upperBound...]), encodingInvalidCharacters: false),
                isWebURL(url)
            else { return nil }

            let title = line[..<separator.lowerBound].dropFirst(2)
            return SearchSource(title: title.isEmpty ? url.host() ?? url.absoluteString : String(title), url: url)
        }
        guard !sources.isEmpty, sources.count == lines.count else { return nil }
        return (String(text[..<footer.lowerBound]), sources)
    }

    static func searchSourceLinks(_ sources: [SearchSource], resolvedGitHubURLs: [URL: URL]) -> AttributedString {
        var links = AttributedString("Sources")
        for (index, source) in sources.enumerated() {
            let destination = resolvedGitHubURLs[source.url] ?? source.url
            let title = githubRepositoryLabel(destination) ?? source.title
            links += AttributedString("\n\(index + 1). ")
            links += webLink(title, to: source.url)
        }
        return links
    }

    static func githubRepositoryLabel(_ url: URL) -> String? {
        guard isWebURL(url), ["github.com", "www.github.com"].contains(url.host()?.lowercased() ?? "")
        else { return nil }

        let parts = url.path().split(separator: "/")
        let siteSections: Set<String> = [
            "about", "account", "apps", "collections", "customers", "enterprise", "events", "features", "login",
            "marketplace", "notifications", "orgs", "search", "security", "settings", "site", "sponsors", "topics",
        ]
        guard parts.count >= 2, !siteSections.contains(parts[0].lowercased()),
            parts[0].wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]*/) != nil
        else { return nil }
        let repo = parts[1].hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        guard repo.wholeMatch(of: /[a-zA-Z0-9_.-]+/) != nil, repo != ".", repo != ".." else { return nil }
        return "GitHub - \(parts[0])/\(repo)"
    }

    /// Renders inline Markdown and shortens displayed web addresses while preserving link targets and code spans.
    static func toolInlineContent(_ text: String) -> AttributedString {
        var content = inlineContent(text)
        for run in content.runs where run.link.map({ !isWebURL($0) }) == true {
            content[run.range].link = nil
        }

        let plainText = String(content.characters)
        let matches = linkDetector?.matches(in: plainText, range: NSRange(plainText.startIndex..., in: plainText)) ?? []
        for match in matches.reversed() {
            guard let url = match.url, isWebURL(url), let range = Range(match.range, in: plainText),
                let lower = AttributedString.Index(range.lowerBound, within: content),
                let upper = AttributedString.Index(range.upperBound, within: content)
            else { continue }
            let address = plainText[range]
            guard address.lowercased().hasPrefix("http://") || address.lowercased().hasPrefix("https://")
            else { continue }

            let span = lower..<upper
            let runs = content[span].runs
            guard !runs.contains(where: {
                $0.link.map { $0 != url } == true || $0.inlinePresentationIntent?.contains(.code) == true
            }) else { continue }

            let compactAddress = address.count > 80 ? "\(address.prefix(48))…\(address.suffix(18))" : String(address)
            let label = githubRepositoryLabel(url) ?? compactAddress
            if label == address {
                content[span].link = url
            } else {
                var link = AttributedString(label, attributes: runs.first?.attributes ?? AttributeContainer())
                link.link = url
                content.replaceSubrange(span, with: link)
            }
        }
        return content
    }

    private static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.host != nil else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func webLink(_ label: String, to url: URL) -> AttributedString {
        var link = AttributedString(label)
        link.link = url
        return link
    }

    static func normalizeBullet(_ line: String) -> String {
        let leadingSpaces = line.prefix { $0 == " " }
        let rest = line.dropFirst(leadingSpaces.count)
        if rest.hasPrefix("* ") || rest.hasPrefix("- ") || rest.hasPrefix("+ ") {
            return "\(leadingSpaces)• \(rest.dropFirst(2))"
        }
        return line
    }

    /// Strips leading Markdown blockquote markers (`>`, `> `, `>> `, `> > `) and returns the nesting level and
    /// remaining text. Returns `(0, line)` when the line is not a blockquote.
    static func parseBlockquotePrefix(_ line: String) -> (level: Int, content: String) {
        var rest = Substring(line)
        var level = 0
        while true {
            let afterSpaces = rest.drop { $0 == " " }
            guard afterSpaces.first == ">" else { break }
            level += 1
            rest = afterSpaces.dropFirst()
            if rest.first == " " {
                rest = rest.dropFirst()
            }
        }
        guard level > 0 else { return (0, line) }
        return (level, String(rest))
    }

    static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...4).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        return (hashes.count, String(rest.dropFirst()))
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let markers = line.filter { !$0.isWhitespace }
        guard markers.count >= 3, let first = markers.first, "-*_".contains(first) else { return false }
        return markers.allSatisfy { $0 == first }
    }

    /// Splits Markdown into the blocks rendered by the Chat.
    static func parseBlocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var textLines: [String] = []
        var quoteLines: [String] = []
        var inCode = false
        var codeLanguage: String?
        var codeLines: [String] = []

        func flushText() {
            while textLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { textLines.removeFirst() }
            while textLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { textLines.removeLast() }
            guard !textLines.isEmpty else { return }
            result.append(.text(textLines.joined(separator: "\n")))
            textLines.removeAll()
        }

        func flushQuote() {
            while quoteLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { quoteLines.removeFirst() }
            while quoteLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { quoteLines.removeLast() }
            guard !quoteLines.isEmpty else { return }
            result.append(.quote(quoteLines.joined(separator: "\n")))
            quoteLines.removeAll()
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(language: codeLanguage, content: codeLines.joined(separator: "\n")))
                    inCode = false
                    codeLanguage = nil
                    codeLines.removeAll()
                } else {
                    flushText()
                    flushQuote()
                    inCode = true
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                }
                continue
            }

            if inCode {
                codeLines.append(line)
                continue
            }

            let quote = parseBlockquotePrefix(line)
            if quote.level > 0 {
                flushText()
                let innerPrefix = quote.level > 1 ? String(repeating: "> ", count: quote.level - 1) : ""
                quoteLines.append(innerPrefix + quote.content)
                continue
            }

            flushQuote()

            if isThematicBreak(trimmed) {
                flushText()
                result.append(.thematicBreak)
            } else if let heading = parseHeading(trimmed) {
                flushText()
                result.append(.heading(level: heading.level, text: heading.text))
            } else {
                textLines.append(normalizeBullet(line))
            }
        }

        if inCode {
            result.append(.code(language: codeLanguage, content: codeLines.joined(separator: "\n")))
        } else {
            flushText()
            flushQuote()
        }

        return result.isEmpty ? [.text(text)] : result
    }
}

/// Reads Google's redirect header for a source label. The browser still opens the original citation link.
enum GoogleSourceRedirects {
    static func isGroundingURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host() == "vertexaisearch.cloud.google.com"
            && (url.port == nil || url.port == 443) && url.user() == nil && url.password() == nil
            && url.path().hasPrefix("/grounding-api-redirect/")
    }

    static func gitHubDestinations(for urls: [URL]) async -> [URL: URL] {
        let urls = Set(urls.filter(isGroundingURL))
        guard !urls.isEmpty else { return [:] }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 6
        let session = URLSession(configuration: configuration, delegate: StopAtRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return await withTaskGroup(of: (URL, URL?).self) { group in
            for url in urls {
                group.addTask {
                    let response = try? await session.bytes(from: url).1
                    return (url, githubDestination(from: response as? HTTPURLResponse))
                }
            }

            var destinations: [URL: URL] = [:]
            for await (source, destination) in group {
                destinations[source] = destination
            }
            return destinations
        }
    }

    static func githubDestination(from response: HTTPURLResponse?) -> URL? {
        guard let response, (300..<400).contains(response.statusCode),
            let address = response.value(forHTTPHeaderField: "Location"), let destination = URL(string: address),
            MarkdownFormatting.githubRepositoryLabel(destination) != nil
        else { return nil }
        return destination
    }

    private final class StopAtRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

/// The Markdown shape of one note line: blockquote depth, heading level, list marker, nesting level, and inline
/// content after those prefixes.
struct NoteLineMarkdown {
    /// Number of leading `>` blockquote markers (`0` when not quoted).
    let quoteLevel: Int
    /// Heading level (`1...6`) when the line (or its quoted content) is a heading, otherwise `0`.
    let headingLevel: Int
    /// `•` for a bullet, `1.` for a numbered item, `nil` otherwise.
    let marker: String?
    let indentLevel: Int
    /// The line's segments with blockquote, heading, or list prefixes removed.
    let segments: [NoteDocument.InlineSegment]

    var isHeading: Bool { headingLevel > 0 }

    /// Plain text of ``segments`` (wiki links as their target).
    var content: String {
        segments.map { segment in
            switch segment {
            case .text(let text): text
            case .wikiLink(let target, _): target
            }
        }.joined()
    }

    /// True for a bare `>` separator line inside a multi-paragraph blockquote.
    var isBlankQuoteLine: Bool {
        quoteLevel > 0 && !isHeading && marker == nil && content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func parse(_ line: NoteDocument.Line) -> NoteLineMarkdown {
        guard let first = line.segments.first, case .text(let leading) = first else {
            return NoteLineMarkdown(quoteLevel: 0, headingLevel: 0, marker: nil, indentLevel: 0, segments: line.segments)
        }
        let quote = MarkdownFormatting.parseBlockquotePrefix(leading)
        let afterQuote = quote.content
        let leadingWhitespace = afterQuote.prefix { $0 == " " || $0 == "\t" }
        let indent = leadingWhitespace.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
        var rest = Substring(afterQuote.dropFirst(leadingWhitespace.count))
        var marker: String?
        var headingLevel = 0

        if line.isHeading {
            headingLevel = line.headingLevel
            rest = rest.drop { $0 == "#" }.drop { $0 == " " }
        } else if quote.level > 0, let quotedHeading = MarkdownFormatting.parseHeading(String(rest)) {
            headingLevel = quotedHeading.level
            rest = Substring(quotedHeading.text)
        } else if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") {
            marker = "•"
            rest = rest.dropFirst(2)
        } else {
            let digits = rest.prefix(while: \.isNumber)
            let afterDigits = rest.dropFirst(digits.count)
            if (1...3).contains(digits.count), afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                marker = "\(digits)."
                rest = afterDigits.dropFirst(2)
            }
        }

        var segments = line.segments
        segments[0] = .text(String(rest))
        return NoteLineMarkdown(
            quoteLevel: quote.level,
            headingLevel: headingLevel,
            marker: marker,
            indentLevel: headingLevel > 0 ? 0 : indent,
            segments: segments
        )
    }
}

/// Groups consecutive quoted lines in a ``NoteDocument`` so they render under one continuous blockquote bar.
enum NoteBodyBlock: Identifiable {
    case blank(Int)
    case line(NoteDocument.Line)
    case quote([NoteDocument.Line])

    var id: Int {
        switch self {
        case .blank(let index): index
        case .line(let line): line.index
        case .quote(let lines): lines[0].index
        }
    }

    static func group(_ lines: [NoteDocument.Line]) -> [NoteBodyBlock] {
        var blocks: [NoteBodyBlock] = []
        var quoteBuffer: [NoteDocument.Line] = []

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            blocks.append(.quote(quoteBuffer))
            quoteBuffer.removeAll()
        }

        for line in lines {
            if line.isEmpty {
                flushQuote()
                blocks.append(.blank(line.index))
            } else if NoteLineMarkdown.parse(line).quoteLevel > 0 {
                quoteBuffer.append(line)
            } else {
                flushQuote()
                blocks.append(.line(line))
            }
        }
        flushQuote()
        return blocks
    }
}
