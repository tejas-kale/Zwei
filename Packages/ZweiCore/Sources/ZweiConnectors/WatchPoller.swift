import Foundation
import ZweiDomain

/// Connector operations for previewing and polling a Watch. Filters are interpreted by their service.
public struct WatchPoller: Sendable {
    private let gmail: (any GmailClient)?
    private let calendar: (any CalendarClient)?
    private let github: (any GitHubClient)?

    public init(gmail: (any GmailClient)? = nil, calendar: (any CalendarClient)? = nil, github: (any GitHubClient)? = nil) {
        self.gmail = gmail
        self.calendar = calendar
        self.github = github
    }

    /// Returns recent matching Items without changing any cursor or handled versions.
    public func preview(_ watch: WatchSpec, limit: Int = 5) async throws -> [ItemDraft] {
        switch watch.service {
        case "gmail":
            guard let gmail else { throw GmailError.notConnected }
            return try await gmail.searchMessages(query: watch.filter, maxResults: max(1, limit)).map {
                ItemDraft(service: .gmail, kind: .email, serviceID: $0.id, title: $0.subject,
                          subtitle: $0.sender, fullText: $0.snippet)
            }
        case "calendar":
            guard let calendar else { throw CalendarError.notConnected }
            return try await calendar.listEvents(query: watch.filter, maxResults: max(1, limit)).map {
                ItemDraft(service: .calendar, kind: .event, serviceID: $0.id, title: $0.summary,
                          subtitle: $0.start, fullText: $0.description, url: $0.htmlLink)
            }
        case "github":
            guard let github else { throw GitHubClientError.notConnected }
            let raw = watch.filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard raw.isEmpty || raw == "all:true" || raw == "all:false" else {
                throw WatchPollError.invalidFilter("GitHub supports all:true or all:false")
            }
            return try await github.listNotifications(includeRead: raw == "all:true", limit: max(1, limit)).map {
                ItemDraft(service: .github, kind: .notification, serviceID: $0.id, title: $0.subjectTitle,
                          subtitle: $0.repository, fullText: "\($0.reason) · \($0.subjectType)", url: $0.htmlURL)
            }
        default:
            throw WatchPollError.unsupportedService(watch.service)
        }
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
