import Foundation
import ZweiDomain
import ZweiMemory

enum MarkdownFormatting {
    enum Block: Hashable {
        case text(String)
        case heading(level: Int, text: String)
        case code(language: String?, content: String)
        case quote(String)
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

    /// Splits Markdown text into top-level blocks (prose, headings, fenced code blocks, and blockquotes).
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

            if let heading = parseHeading(trimmed) {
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
