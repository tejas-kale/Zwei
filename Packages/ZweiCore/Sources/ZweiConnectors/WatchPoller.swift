import Foundation
import ZweiDomain

/// Connector operations for previewing and polling a Watch. Filters are interpreted by their service.
public struct WatchPoller: Sendable {
    private let gmail: (any GmailClient)?
    private let calendar: (any CalendarClient)?
    private let github: (any GitHubClient)?
    private let googleAccounts: GoogleAccountProvider?

    public init(gmail: (any GmailClient)? = nil, calendar: (any CalendarClient)? = nil,
                github: (any GitHubClient)? = nil, googleAccounts: GoogleAccountProvider? = nil) {
        self.gmail = gmail
        self.calendar = calendar
        self.github = github
        self.googleAccounts = googleAccounts
    }

    /// Reads changes without mutating the caller's stored progress.
    public func poll(_ watch: WatchSpec, cursor: String?) async throws -> WatchPollBatch {
        if let accounts = try await selectedGoogleAccounts(for: watch) {
            let previous = cursor.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
            var cursors = previous ?? [:]
            var items: [ItemDraft] = []
            for account in accounts {
                let key = account.keepsLegacyIDs ? "oauth-tokens" : account.id
                let oldCursor = previous?[key] ?? (previous == nil && account.keepsLegacyIDs ? cursor : nil)
                let poller = WatchPoller(gmail: account.gmail, calendar: account.calendar)
                let batch = try await poller.poll(watch, cursor: oldCursor)
                cursors[key] = batch.cursor
                items += batch.items.map(account.item)
            }
            let encoded = try JSONEncoder().encode(cursors)
            return WatchPollBatch(items: items, cursor: String(decoding: encoded, as: UTF8.self))
        }
        switch watch.service {
        case "gmail":
            guard let gmail else { throw GmailError.notConnected }
            return try await gmail.pollWatch(query: watch.filter, cursor: cursor)
        case "calendar":
            guard let calendar else { throw CalendarError.notConnected }
            let page = try await calendar.syncEvents(syncToken: cursor)
            guard let next = page.nextSyncToken, !next.isEmpty else { throw CalendarError.apiError(0, "Missing sync token") }
            let matches = Set(try await calendar.searchWatchEvents(query: watch.filter).map(\.id))
            let items = page.events.filter { $0.status != "cancelled" && matches.contains($0.id) }.map {
                ItemDraft(service: .calendar, kind: .event, serviceID: $0.id, title: $0.summary, subtitle: $0.start,
                    fullText: "\($0.summary)\n\($0.start) – \($0.end)\n\($0.location)\n\($0.description)\n\($0.updated)", url: $0.htmlLink)
            }
            return WatchPollBatch(items: items, cursor: next)
        case "github":
            guard let github else { throw GitHubClientError.notConnected }
            let filter = try GitHubNotificationFilter(watch.filter)
            let page = try await github.pollNotifications(lastModified: cursor, includeRead: filter.all, participating: filter.participating)
            let items = page.notifications.map {
                ItemDraft(service: .github, kind: .notification, serviceID: $0.id, title: $0.subjectTitle,
                    subtitle: $0.repository, fullText: "\($0.subjectTitle)\n\($0.repository)\n\($0.reason)\n\($0.subjectType)\n\($0.updatedAt ?? "")", url: $0.htmlURL)
            }
            return WatchPollBatch(items: items, cursor: page.lastModified)
        default:
            throw WatchPollError.unsupportedService(watch.service)
        }
    }

    /// Returns recent matching Items without changing any cursor or handled versions.
    public func preview(_ watch: WatchSpec, limit: Int = 5) async throws -> [ItemDraft] {
        if let accounts = try await selectedGoogleAccounts(for: watch) {
            var results: [ItemDraft] = []
            for account in accounts {
                let poller = WatchPoller(gmail: account.gmail, calendar: account.calendar)
                results += try await poller.preview(watch, limit: limit).map(account.item)
            }
            return results
        }
        switch watch.service {
        case "gmail":
            guard let gmail else { throw GmailError.notConnected }
            return try await gmail.searchMessages(query: watch.filter, maxResults: max(1, limit)).map {
                ItemDraft(service: .gmail, kind: .email, serviceID: $0.id, title: $0.subject,
                          subtitle: $0.sender, fullText: $0.snippet)
            }
        case "calendar":
            guard let calendar else { throw CalendarError.notConnected }
            let events = try await calendar.searchWatchEvents(query: watch.filter)
            return events.sorted { $0.updated > $1.updated }.prefix(max(1, limit)).map {
                ItemDraft(service: .calendar, kind: .event, serviceID: $0.id, title: $0.summary,
                          subtitle: $0.start, fullText: $0.description, url: $0.htmlLink)
            }
        case "github":
            guard let github else { throw GitHubClientError.notConnected }
            let filter = try GitHubNotificationFilter(watch.filter)
            return try await github.listNotifications(includeRead: filter.all, participating: filter.participating, limit: max(1, limit)).map {
                ItemDraft(service: .github, kind: .notification, serviceID: $0.id, title: $0.subjectTitle,
                          subtitle: $0.repository, fullText: "\($0.reason) · \($0.subjectType)", url: $0.htmlURL)
            }
        default:
            throw WatchPollError.unsupportedService(watch.service)
        }
    }
    private func selectedGoogleAccounts(for watch: WatchSpec) async throws -> [GoogleConnectorAccount]? {
        guard let googleAccounts, watch.service == "gmail" || watch.service == "calendar" else { return nil }
        let requested = watch.account?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let accounts = try await googleAccounts().filter { account in
            (requested.isEmpty || account.id.lowercased() == requested)
                && (watch.service == "gmail" ? account.gmail != nil : account.calendar != nil)
        }
        guard !accounts.isEmpty else {
            if !requested.isEmpty { throw GoogleAccountError.unavailable(requested) }
            if watch.service == "calendar" { throw CalendarError.notConnected }
            throw GmailError.notConnected
        }
        return accounts
    }

}

public enum WatchPollError: Error, LocalizedError, Sendable {
    case unsupportedService(String)
    case invalidFilter(String)
    public var errorDescription: String? {
        switch self {
        case .unsupportedService(let service): "Watch preview is unavailable for \(service)."
        case .invalidFilter(let detail): detail
        }
    }
}

/// A completed service poll; progress is committed only by the caller after processing its Items.
public struct WatchPollBatch: Sendable {
    public let items: [ItemDraft]
    public let cursor: String
    public init(items: [ItemDraft], cursor: String) { self.items = items; self.cursor = cursor }
}

/// The boolean filters supported by GitHub's notifications endpoint. Unknown or repeated fields are errors.
private struct GitHubNotificationFilter {
    var all = false
    var participating = false

    init(_ raw: String) throws {
        var seen = Set<String>()
        for field in raw.lowercased().split(whereSeparator: \.isWhitespace) {
            let pair = field.split(separator: ":", omittingEmptySubsequences: false)
            guard pair.count == 2, ["all", "participating"].contains(String(pair[0])),
                  ["true", "false"].contains(String(pair[1])), seen.insert(String(pair[0])).inserted else {
                throw WatchPollError.invalidFilter("GitHub supports all:true or all:false and participating:true or participating:false.")
            }
            if pair[0] == "all" { all = pair[1] == "true" }
            else { participating = pair[1] == "true" }
        }
    }
}
