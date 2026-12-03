import CryptoKit
import Foundation

/// Which connected service an Item came from. Open-ended so new connectors (such as Calendar) can add constants.
public struct ItemService: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let gmail = ItemService(rawValue: "gmail")
    public static let github = ItemService(rawValue: "github")
    public static let x = ItemService(rawValue: "x")
    public static let calendar = ItemService(rawValue: "calendar")
    public static let reminders = ItemService(rawValue: "reminders")
}

/// What kind of thing an Item represents within its service. Open-ended.
public struct ItemKind: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let email = ItemKind(rawValue: "email")
    public static let pullRequest = ItemKind(rawValue: "pullRequest")
    public static let issue = ItemKind(rawValue: "issue")
    public static let repository = ItemKind(rawValue: "repository")
    public static let notification = ItemKind(rawValue: "notification")
    public static let post = ItemKind(rawValue: "post")
    public static let list = ItemKind(rawValue: "list")
    public static let event = ItemKind(rawValue: "event")
    public static let attachment = ItemKind(rawValue: "attachment")
    public static let reminder = ItemKind(rawValue: "reminder")
}

/// Deterministic identity of one stored version of an Item's full text.
///
/// Derived from `(service, serviceID, sha256(cappedText))` so fetching the same version twice shares one stored copy,
/// while a changed Item (such as a PR with a new comment) gets a new version alongside the earlier one.
public struct ItemVersionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// One structured metadata field shown on an Item card and returned to the model (e.g. From, State, Labels).
public struct ItemDetail: Hashable, Codable, Sendable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

/// Metadata for an attachment on an Item. Files themselves are never stored; a Turn that needs one fetches it again.
public struct ItemAttachment: Hashable, Codable, Sendable {
    public var name: String
    public var mimeType: String
    public var sizeBytes: Int?
    public var reference: String

    public init(name: String, mimeType: String, sizeBytes: Int? = nil, reference: String) {
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.reference = reference
    }
}

/// Payload carried by a ``SourceEntry`` of kind ``EntryKind/toolCall``.
public struct ToolCallPayload: Hashable, Codable, Sendable {
    public var toolName: String
    public var arguments: [String: String]
    public var summary: String?
    /// Set on a Workflow Run's tool calls: the claim attempt that made it. It shows only once a Post of that attempt
    /// exists, so a Run that dies or fails leaves nothing in the Chat (§5.9).
    public var runAttempt: Int?

    public init(toolName: String, arguments: [String: String] = [:], summary: String? = nil, runAttempt: Int? = nil) {
        self.toolName = toolName
        self.arguments = arguments
        self.summary = summary
        self.runAttempt = runAttempt
    }
}

/// Payload carried by a ``SourceEntry`` of kind ``EntryKind/item``.
///
/// Holds details, a short preview, the service reference, attachments metadata, and a pointer (`versionID`) to the
/// shared full text stored once per version.
public struct ItemPayload: Hashable, Codable, Sendable {
    public var service: ItemService
    public var kind: ItemKind
    public var serviceID: String
    public var versionID: ItemVersionID
    public var title: String
    public var subtitle: String?
    public var details: [ItemDetail]
    public var preview: String
    public var url: URL?
    public var attachments: [ItemAttachment]
    public var isTruncated: Bool
    public var fullTextBytes: Int

    public init(
        service: ItemService,
        kind: ItemKind,
        serviceID: String,
        versionID: ItemVersionID,
        title: String,
        subtitle: String? = nil,
        details: [ItemDetail] = [],
        preview: String,
        url: URL? = nil,
        attachments: [ItemAttachment] = [],
        isTruncated: Bool = false,
        fullTextBytes: Int = 0
    ) {
        self.service = service
        self.kind = kind
        self.serviceID = serviceID
        self.versionID = versionID
        self.title = title
        self.subtitle = subtitle
        self.details = details
        self.preview = preview
        self.url = url
        self.attachments = attachments
        self.isTruncated = isTruncated
        self.fullTextBytes = fullTextBytes
    }
}

/// An Item produced by a connector tool before it is persisted into Source.
public struct ItemDraft: Hashable, Codable, Sendable {
    public var service: ItemService
    public var kind: ItemKind
    public var serviceID: String
    public var title: String
    public var subtitle: String?
    public var details: [ItemDetail]
    public var preview: String
    public var fullText: String
    public var url: URL?
    public var attachments: [ItemAttachment]

    public init(
        service: ItemService,
        kind: ItemKind,
        serviceID: String,
        title: String,
        subtitle: String? = nil,
        details: [ItemDetail] = [],
        preview: String? = nil,
        fullText: String,
        url: URL? = nil,
        attachments: [ItemAttachment] = []
    ) {
        self.service = service
        self.kind = kind
        self.serviceID = serviceID
        self.title = title
        self.subtitle = subtitle
        self.details = details
        self.preview = preview ?? ItemPreview.make(from: fullText)
        self.fullText = fullText
        self.url = url
        self.attachments = attachments
    }
}

/// Stored full text for one version of an Item, shared by every Source entry that fetched it.
///
/// Text past ``maxBytes`` (~256 KB) is cut on a UTF-8 boundary with a marker. Versions larger than
/// ``cloudKitAssetThresholdBytes`` sync as a CloudKit asset rather than an inline field. Never aged.
public struct ItemContent: Hashable, Codable, Sendable {
    /// Maximum stored UTF-8 byte length (~256 KB).
    public static let maxBytes = 256 * 1024
    /// Threshold above which CloudKit sync stores the text as a `CKAsset` (64 KB).
    public static let cloudKitAssetThresholdBytes = 64 * 1024

    public let versionID: ItemVersionID
    public let service: ItemService
    public let serviceID: String
    public let text: String
    public let isTruncated: Bool
    public let byteCount: Int

    /// Whether CloudKit sync should store this version's text as a `CKAsset` rather than an inline encrypted field.
    public var syncsAsCloudKitAsset: Bool { byteCount > Self.cloudKitAssetThresholdBytes }

    public init(
        versionID: ItemVersionID,
        service: ItemService,
        serviceID: String,
        text: String,
        isTruncated: Bool,
        byteCount: Int? = nil
    ) {
        self.versionID = versionID
        self.service = service
        self.serviceID = serviceID
        self.text = text
        self.isTruncated = isTruncated
        self.byteCount = byteCount ?? text.utf8.count
    }

    /// Builds a capped ``ItemContent`` with a deterministic ``ItemVersionID``.
    public static func make(
        service: ItemService,
        serviceID: String,
        fullText: String,
        url: URL? = nil,
        maxBytes: Int = ItemContent.maxBytes
    ) -> ItemContent {
        let (capped, truncated) = cap(fullText, url: url, maxBytes: maxBytes)
        let bytes = capped.utf8.count
        let digest = SHA256.hash(data: Data(capped.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let versionID = ItemVersionID("\(service.rawValue):\(serviceID):\(hex.prefix(32))")
        return ItemContent(
            versionID: versionID,
            service: service,
            serviceID: serviceID,
            text: capped,
            isTruncated: truncated,
            byteCount: bytes
        )
    }

    private static func cap(_ text: String, url: URL?, maxBytes: Int) -> (String, Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        let marker: String =
            if let url {
                "\n\n[Cut at 256 KB — original: \(url.absoluteString)]"
            } else {
                "\n\n[Cut at 256 KB]"
            }
        let budget = max(0, maxBytes - marker.utf8.count)
        let prefix = utf8Prefix(of: text, maxBytes: budget)
        return (prefix + marker, true)
    }

    private static func utf8Prefix(of text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            let charBytes = text[index].utf8.count
            if used + charBytes > maxBytes { break }
            used += charBytes
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}

/// Builds short, single-paragraph previews from Item text.
public enum ItemPreview {
    public static let defaultMaxLength = 280

    public static func make(from text: String, fallback: String = "", maxLength: Int = defaultMaxLength) -> String {
        let collapsed = collapseWhitespace(text)
        let source = collapsed.isEmpty ? collapseWhitespace(fallback) : collapsed
        guard source.count > maxLength else { return source }
        let limit = max(1, maxLength - 1)
        let end = source.index(source.startIndex, offsetBy: limit)
        let slice = String(source[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return slice + "…"
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Deterministic paging of Item full text for `read_item(id, page)` (~8K tokens per page).
public enum ItemPaging {
    /// Approximate 8K-token page size (~4 characters per token).
    public static let defaultPageSizeChars = 32_000

    public struct Page: Hashable, Sendable {
        public let pageNumber: Int
        public let totalPages: Int
        public let text: String

        public init(pageNumber: Int, totalPages: Int, text: String) {
            self.pageNumber = pageNumber
            self.totalPages = totalPages
            self.text = text
        }
    }

    /// Splits `text` into pages of up to `pageSize` characters.
    public static func pages(of text: String, pageSize: Int = defaultPageSizeChars) -> [String] {
        let size = max(1, pageSize)
        guard !text.isEmpty else { return [""] }
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let remaining = text.distance(from: start, to: text.endIndex)
            if remaining <= size {
                result.append(String(text[start..<text.endIndex]))
                break
            }
            let hardEnd = text.index(start, offsetBy: size)
            // Prefer splitting on a newline within the last 10% of the page for cleaner readability.
            let lookback = max(1, size / 10)
            let searchStart = text.index(hardEnd, offsetBy: -lookback)
            let splitEnd: String.Index
            if let newline = text[searchStart..<hardEnd].lastIndex(of: "\n") {
                splitEnd = text.index(after: newline)
            } else {
                splitEnd = hardEnd
            }
            result.append(String(text[start..<splitEnd]))
            start = splitEnd
        }
        return result
    }

    /// Returns the 1-based `number` page of `text`, or `nil` if out of range.
    public static func page(_ text: String, number: Int, pageSize: Int = defaultPageSizeChars) -> Page? {
        guard number >= 1 else { return nil }
        let all = pages(of: text, pageSize: pageSize)
        guard number <= all.count else { return nil }
        return Page(pageNumber: number, totalPages: all.count, text: all[number - 1])
    }

    /// Number of pages `text` splits into at `pageSize`.
    public static func pageCount(of text: String, pageSize: Int = defaultPageSizeChars) -> Int {
        pages(of: text, pageSize: pageSize).count
    }
}
