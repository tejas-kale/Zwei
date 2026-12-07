import Foundation
import ZweiDomain

/// Extracted text content of a fetched public web page.
public struct WebPage: Sendable, Equatable {
    public let url: URL
    public let title: String?
    public let text: String

    public init(url: URL, title: String? = nil, text: String) {
        self.url = url
        self.title = title
        self.text = text
    }
}

/// Fetches a public web page and extracts its readable text.
public typealias URLFetcher = @Sendable (URL) async throws -> WebPage

/// Fetches and extracts readable text from public HTTP(S) URLs, both for the `read_url` tool and for prefetching URLs
/// mentioned in a user's prompt.
public enum WebPageReader {
    public static let toolName = "read_url"
    public static let maxCharacters = 24_000
    public static let maxResponseBytes = 2 * 1024 * 1024
    public static let maxPrefetchURLs = 3

    /// System-prompt guidance included when `read_url` is registered.
    public static let guidance =
        "When the user shares a URL or asks you to read a web page, use the page contents attached to their message if "
        + "present, or call read_url to fetch the page. If a page cannot be fetched directly (for example, blocked or "
        + "JavaScript-only), fall back to google_search."

    public enum Failure: LocalizedError, Equatable {
        case invalidURL
        case httpError(Int)
        case emptyContent

        public var errorDescription: String? {
            switch self {
            case .invalidURL: "Only valid http:// and https:// URLs can be read."
            case .httpError(let status): "The page returned HTTP \(status)."
            case .emptyContent: "The page had no readable text content."
            }
        }
    }

    /// Default live fetcher used by the app.
    public static let liveFetcher: URLFetcher = { url in
        try await fetch(url)
    }

    /// A callable Chat tool that fetches and reads a public web page.
    public static func tool(fetcher: @escaping URLFetcher = liveFetcher) -> ChatTool {
        ChatTool(
            name: toolName,
            description:
                "Fetch and read the readable text contents of a public web page at an http:// or https:// URL.",
            parameters: [
                "url": "The http:// or https:// URL of the web page to fetch and read"
            ]
        ) { arguments, _ in
            let raw = (arguments["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: raw), isSupportedURL(url) else {
                return ChatToolOutput(text: Failure.invalidURL.localizedDescription)
            }
            do {
                let page = try await fetcher(url)
                return ChatToolOutput(text: formatToolOutput(page))
            } catch {
                return ChatToolOutput(
                    text:
                        "Could not read \(url.absoluteString): \(error.localizedDescription) "
                        + "You can try google_search instead."
                )
            }
        }
    }

    /// Extracts unique `http://` and `https://` URLs from `text` in order of appearance.
    public static func extractURLs(from text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<URL>()
        var urls: [URL] = []
        for match in detector.matches(in: text, options: [], range: range) {
            guard var url = match.url else { continue }
            if url.absoluteString.hasSuffix("?"),
                let trimmed = URL(string: String(url.absoluteString.dropLast()))
            {
                url = trimmed
            }
            guard isSupportedURL(url), seen.insert(url).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    /// Fetches `url` and extracts its readable text (HTML or plain text).
    public static func fetch(_ url: URL, session: URLSession? = nil, timeout: TimeInterval = 15) async throws -> WebPage {
        guard isSupportedURL(url) else { throw Failure.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("text/html, text/plain, application/xhtml+xml, */*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Zwei/1.0", forHTTPHeaderField: "User-Agent")

        let ownsSession = session == nil
        let activeSession: URLSession =
            if let session {
                session
            } else {
                {
                    let config = URLSessionConfiguration.ephemeral
                    config.requestCachePolicy = .reloadIgnoringLocalCacheData
                    config.urlCache = nil
                    return URLSession(configuration: config)
                }()
            }
        defer { if ownsSession { activeSession.finishTasksAndInvalidate() } }

        let (data, response) = try await activeSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.emptyContent }
        guard (200..<300).contains(http.statusCode) else { throw Failure.httpError(http.statusCode) }

        let cappedData = data.count > maxResponseBytes ? data.prefix(maxResponseBytes) : data
        let rawText = String(data: cappedData, encoding: .utf8) ?? String(data: cappedData, encoding: .isoLatin1) ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let isHTML =
            contentType.contains("html")
            || rawText.range(of: #"(?i)<(!doctype\s+html|html|body)\b"#, options: .regularExpression) != nil

        let title: String?
        let extracted: String
        if isHTML {
            (title, extracted) = extractText(fromHTML: rawText)
        } else {
            title = nil
            extracted = normalizeWhitespace(rawText)
        }

        guard !extracted.isEmpty else { throw Failure.emptyContent }
        let finalURL = http.url ?? url
        return WebPage(url: finalURL, title: title, text: truncate(extracted))
    }

    /// Formats prefetched pages to append to a user prompt submitted to the model.
    static func formatPrefetchedPages(_ pages: [WebPage]) -> String {
        guard !pages.isEmpty else { return "" }
        let blocks = pages.map { page -> String in
            var header = "<web_page url=\"\(page.url.absoluteString)\""
            if let title = page.title, !title.isEmpty {
                header += " title=\"\(title.replacingOccurrences(of: "\"", with: "'"))\""
            }
            header += ">"
            return "\(header)\n\(page.text)\n</web_page>"
        }
        return blocks.joined(separator: "\n\n")
    }

    static func formatToolOutput(_ page: WebPage) -> String {
        var lines: [String] = []
        if let title = page.title, !title.isEmpty {
            lines.append("Title: \(title)")
        }
        lines.append("URL: \(page.url.absoluteString)")
        lines.append("")
        lines.append(page.text)
        return lines.joined(separator: "\n")
    }

    static func extractText(fromHTML html: String) -> (title: String?, text: String) {
        let title = extractTitle(fromHTML: html)
        var working = html
        let removablePatterns = [
            #"(?is)<!--.*?-->"#,
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
        ]
        for pattern in removablePatterns {
            working = working.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        let blockPatterns = [
            #"(?i)<br\s*/?>"#,
            #"(?i)</(p|div|li|h[1-6]|tr|blockquote|article|section|header|footer|pre)>"#,
        ]
        for pattern in blockPatterns {
            working = working.replacingOccurrences(of: pattern, with: "\n", options: .regularExpression)
        }
        working = working.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        working = decodeHTMLEntities(working)
        return (title, normalizeWhitespace(working))
    }

    private static func extractTitle(fromHTML html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)<title\b[^>]*>(.*?)</title>"#),
            let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
            let range = Range(match.range(at: 1), in: html)
        else { return nil }
        let raw = decodeHTMLEntities(String(html[range]))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&rsquo;", "’"),
            ("&lsquo;", "‘"),
            ("&rdquo;", "”"),
            ("&ldquo;", "“"),
            ("&hellip;", "…"),
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        if let regex = try? NSRegularExpression(pattern: #"&#(x[0-9A-Fa-f]+|[0-9]+);"#) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: result),
                    let codeRange = Range(match.range(at: 1), in: result)
                else { continue }
                let token = String(result[codeRange])
                let scalarValue: UInt32? =
                    if token.hasPrefix("x") || token.hasPrefix("X") {
                        UInt32(token.dropFirst(), radix: 16)
                    } else {
                        UInt32(token, radix: 10)
                    }
                if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                    result.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        return result
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                line.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
        var output: [String] = []
        var previousWasBlank = false
        for line in lines {
            if line.isEmpty {
                if !previousWasBlank && !output.isEmpty {
                    output.append("")
                }
                previousWasBlank = true
            } else {
                output.append(line)
                previousWasBlank = false
            }
        }
        while output.last == "" { output.removeLast() }
        return output.joined(separator: "\n")
    }

    private static func truncate(_ text: String) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(maxCharacters)) + "\n\n[Truncated]"
    }

    private static func isSupportedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }
}
