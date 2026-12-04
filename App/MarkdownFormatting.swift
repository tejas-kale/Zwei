import Foundation
import ZweiDomain

enum MarkdownFormatting {
    static func sourcePreview(_ entry: SourceEntry) -> AttributedString {
        guard entry.kind == .reply || entry.kind == .post else { return AttributedString(entry.text) }
        let markdown = entry.text.components(separatedBy: .newlines).map(normalizeBullet).joined(separator: "\n")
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
}
