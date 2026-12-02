import Foundation

/// An attendee on a Google Calendar event.
public struct CalendarAttendee: Hashable, Codable, Sendable {
    public var email: String
    public var displayName: String?
    public var responseStatus: String?

    public init(email: String, displayName: String? = nil, responseStatus: String? = nil) {
        self.email = email
        self.displayName = displayName
        self.responseStatus = responseStatus
    }

    public var formatted: String {
        let name: String =
            if let displayName, !displayName.isEmpty {
                "\(displayName) <\(email)>"
            } else {
                email
            }
        if let responseStatus, !responseStatus.isEmpty {
            return "\(name) (\(responseStatus))"
        }
        return name
    }
}

/// Metadata for an attachment on a Google Calendar event. Files themselves are never downloaded or stored.
public struct CalendarAttachment: Hashable, Codable, Sendable {
    public var title: String
    public var mimeType: String
    public var fileURL: String

    public init(title: String, mimeType: String = "application/octet-stream", fileURL: String) {
        self.title = title
        self.mimeType = mimeType
        self.fileURL = fileURL
    }
}

/// One Google Calendar event decoded from the Calendar REST API v3.
public struct CalendarEvent: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public var calendarID: String
    public var summary: String
    public var description: String
    public var location: String
    public var start: String
    public var end: String
    public var isAllDay: Bool
    public var status: String
    public var organizer: String
    public var attendees: [CalendarAttendee]
    public var htmlLink: URL?
    public var hangoutLink: URL?
    public var updated: String
    public var attachments: [CalendarAttachment]

    public init(
        id: String,
        calendarID: String = "primary",
        summary: String,
        description: String = "",
        location: String = "",
        start: String,
        end: String,
        isAllDay: Bool = false,
        status: String = "confirmed",
        organizer: String = "",
        attendees: [CalendarAttendee] = [],
        htmlLink: URL? = nil,
        hangoutLink: URL? = nil,
        updated: String = "",
        attachments: [CalendarAttachment] = []
    ) {
        self.id = id
        self.calendarID = calendarID
        self.summary = summary
        self.description = description
        self.location = location
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.status = status
        self.organizer = organizer
        self.attendees = attendees
        self.htmlLink = htmlLink
        self.hangoutLink = hangoutLink
        self.updated = updated
        self.attachments = attachments
    }
}

/// One incremental or full sync result from Google Calendar's `syncToken` API.
public struct CalendarSyncPage: Hashable, Codable, Sendable {
    public var events: [CalendarEvent]
    public var nextSyncToken: String?
    public var didFullSync: Bool

    public init(events: [CalendarEvent], nextSyncToken: String?, didFullSync: Bool) {
        self.events = events
        self.nextSyncToken = nextSyncToken
        self.didFullSync = didFullSync
    }
}

/// Errors from Google Calendar API calls. Never includes tokens in error messages.
public enum CalendarError: Error, Hashable, Sendable, LocalizedError {
    case notConnected
    case reconsentRequired
    case syncTokenExpired
    case eventNotFound(String)
    case apiError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "Google Calendar is not connected. Connect your Google account in Settings."
        case .reconsentRequired:
            "Google Calendar needs a one-off re-consent in Settings to add Calendar access."
        case .syncTokenExpired:
            "Google Calendar sync token expired; a full sync is required."
        case .eventNotFound(let id):
            "Google Calendar event not found: \(id)"
        case .apiError(let status, let detail):
            "Google Calendar request failed (HTTP \(status)): \(detail)"
        }
    }
}

/// Read access to the user's Google Calendar via the Google Calendar REST API v3 (no EventKit).
public protocol CalendarClient: Sendable {
    func listEvents(
        calendarID: String,
        timeMin: Date?,
        timeMax: Date?,
        query: String?,
        maxResults: Int
    ) async throws -> [CalendarEvent]

    func getEvent(calendarID: String, eventID: String) async throws -> CalendarEvent

    /// Polls changes using Google Calendar's `syncToken` mechanism.
    ///
    /// Pass `nil` for an initial full sync; pass the previous page's `nextSyncToken` for incremental updates.
    /// If the server rejects an expired token with HTTP 410 Gone, implementations recover with a full re-sync
    /// (`didFullSync == true`) and return a fresh `nextSyncToken`.
    func syncEvents(calendarID: String, syncToken: String?) async throws -> CalendarSyncPage
    func searchWatchEvents(query: String) async throws -> [CalendarEvent]
}

public extension CalendarClient {
    func searchWatchEvents(query: String) async throws -> [CalendarEvent] {
        try await listEvents(calendarID: "primary", timeMin: nil, timeMax: nil, query: query, maxResults: Int.max)
    }
    func listEvents(
        timeMin: Date? = nil,
        timeMax: Date? = nil,
        query: String? = nil,
        maxResults: Int = 25
    ) async throws -> [CalendarEvent] {
        try await listEvents(
            calendarID: "primary",
            timeMin: timeMin,
            timeMax: timeMax,
            query: query,
            maxResults: maxResults
        )
    }

    func getEvent(eventID: String) async throws -> CalendarEvent {
        try await getEvent(calendarID: "primary", eventID: eventID)
    }

    func syncEvents(syncToken: String?) async throws -> CalendarSyncPage {
        try await syncEvents(calendarID: "primary", syncToken: syncToken)
    }
}
