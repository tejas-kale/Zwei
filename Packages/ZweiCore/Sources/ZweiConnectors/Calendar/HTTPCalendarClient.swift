import Foundation

/// Google Calendar REST API v3 client backed by ``GmailOAuthClient`` (sharing the Personal-mode Google Cloud project)
/// and `URLSession`. Never uses EventKit.
public struct HTTPCalendarClient: CalendarClient, Sendable {
    public let baseURL: URL
    let oauth: GmailOAuthClient
    let session: URLSession

    public init(
        oauth: GmailOAuthClient,
        baseURL: URL = URL(string: "https://www.googleapis.com")!,
        session: URLSession = .shared
    ) {
        self.oauth = oauth
        self.baseURL = baseURL
        self.session = session
    }

    public func listEvents(
        calendarID: String = "primary",
        timeMin: Date? = nil,
        timeMax: Date? = nil,
        query: String? = nil,
        maxResults: Int = 25
    ) async throws -> [CalendarEvent] {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "singleEvents", value: "true"),
            URLQueryItem(name: "orderBy", value: "startTime"),
            URLQueryItem(name: "maxResults", value: String(max(1, min(maxResults, 250)))),
        ]
        if let timeMin {
            queryItems.append(URLQueryItem(name: "timeMin", value: Self.rfc3339String(from: timeMin)))
        }
        if let timeMax {
            queryItems.append(URLQueryItem(name: "timeMax", value: Self.rfc3339String(from: timeMax)))
        }
        if let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            queryItems.append(URLQueryItem(name: "q", value: trimmed))
        }

        let path = "/calendar/v3/calendars/\(Self.encodePathSegment(calendarID))/events"
        let (data, status) = try await get(path: path, queryItems: queryItems)
        guard (200..<300).contains(status) else {
            throw CalendarError.apiError(status, Self.extractErrorMessage(from: data) ?? "Request failed")
        }
        let response = try JSONDecoder().decode(EventsListResponse.self, from: data)
        return (response.items ?? []).map { Self.event(from: $0, calendarID: calendarID) }
    }

    /// Searches every matching event page separately from sync, which cannot accept a `q` parameter.
    public func searchWatchEvents(query: String) async throws -> [CalendarEvent] {
        let path = "/calendar/v3/calendars/primary/events"
        var result: [CalendarEvent] = []
        var token: String?
        var visited = Set<String>()
        repeat {
            var params = [URLQueryItem(name: "maxResults", value: "2500")]
            if !query.isEmpty { params.append(URLQueryItem(name: "q", value: query)) }
            if let token {
                guard visited.insert(token).inserted else { throw CalendarError.apiError(0, "Repeated page token") }
                params.append(URLQueryItem(name: "pageToken", value: token))
            }
            let (data, status) = try await get(path: path, queryItems: params)
            guard (200..<300).contains(status) else { throw CalendarError.apiError(status, "Watch search failed") }
            let page = try JSONDecoder().decode(EventsListResponse.self, from: data)
            result.append(contentsOf: (page.items ?? []).map { Self.event(from: $0, calendarID: "primary") })
            token = page.nextPageToken
        } while token != nil
        return result
    }

    public func getEvent(calendarID: String = "primary", eventID: String) async throws -> CalendarEvent {
        let path =
            "/calendar/v3/calendars/\(Self.encodePathSegment(calendarID))/events/\(Self.encodePathSegment(eventID))"
        let (data, status) = try await get(path: path)
        if status == 404 {
            throw CalendarError.eventNotFound(eventID)
        }
        guard (200..<300).contains(status) else {
            throw CalendarError.apiError(status, Self.extractErrorMessage(from: data) ?? "Request failed")
        }
        let raw = try JSONDecoder().decode(RawEvent.self, from: data)
        return Self.event(from: raw, calendarID: calendarID)
    }

    public func syncEvents(calendarID: String = "primary", syncToken: String?) async throws -> CalendarSyncPage {
        do {
            return try await fetchSyncPages(calendarID: calendarID, syncToken: syncToken)
        } catch CalendarError.syncTokenExpired {
            // Google Calendar API returns 410 Gone when a syncToken is invalidated; recover with a full re-sync.
            return try await fetchSyncPages(calendarID: calendarID, syncToken: nil)
        }
    }

    // MARK: Sync pagination

    private func fetchSyncPages(calendarID: String, syncToken: String?) async throws -> CalendarSyncPage {
        let path = "/calendar/v3/calendars/\(Self.encodePathSegment(calendarID))/events"
        var allEvents: [CalendarEvent] = []
        var pageToken: String?
        var nextSyncToken: String?
        let isFullSync = (syncToken == nil || syncToken?.isEmpty == true)

        repeat {
            var queryItems: [URLQueryItem] = []
            if let syncToken, !syncToken.isEmpty {
                queryItems.append(URLQueryItem(name: "syncToken", value: syncToken))
            }
            if let pageToken, !pageToken.isEmpty {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let (data, status) = try await get(path: path, queryItems: queryItems)
            if status == 410 {
                throw CalendarError.syncTokenExpired
            }
            guard (200..<300).contains(status) else {
                throw CalendarError.apiError(status, Self.extractErrorMessage(from: data) ?? "Request failed")
            }
            let page = try JSONDecoder().decode(EventsListResponse.self, from: data)
            allEvents.append(contentsOf: (page.items ?? []).map { Self.event(from: $0, calendarID: calendarID) })
            pageToken = page.nextPageToken
            if let token = page.nextSyncToken {
                nextSyncToken = token
            }
        } while pageToken != nil

        return CalendarSyncPage(events: allEvents, nextSyncToken: nextSyncToken, didFullSync: isFullSync)
    }

    // MARK: HTTP

    private func accessToken() async throws -> String {
        do {
            return try await oauth.validAccessToken(requiring: GmailOAuth.calendarEventsScope)
        } catch GmailError.notConnected {
            throw CalendarError.notConnected
        } catch GmailError.missingScope {
            throw CalendarError.reconsentRequired
        }
    }

    private func get(path: String, queryItems: [URLQueryItem] = []) async throws -> (Data, Int) {
        let token = try await accessToken()
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        if !queryItems.isEmpty { components.queryItems = queryItems }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    private static func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    private static func rfc3339String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = object["error"] as? [String: Any],
            let message = error["message"] as? String
        else { return nil }
        return message
    }

    // MARK: Wire decoding

    private struct EventsListResponse: Decodable {
        let items: [RawEvent]?
        let nextPageToken: String?
        let nextSyncToken: String?
    }

    private struct RawEvent: Decodable {
        struct EventDateTime: Decodable {
            let dateTime: String?
            let date: String?
        }

        struct Person: Decodable {
            let email: String?
            let displayName: String?
            let responseStatus: String?
        }

        struct RawAttachment: Decodable {
            let title: String?
            let mimeType: String?
            let fileUrl: String?
        }

        let id: String
        let summary: String?
        let description: String?
        let location: String?
        let status: String?
        let htmlLink: String?
        let hangoutLink: String?
        let updated: String?
        let start: EventDateTime?
        let end: EventDateTime?
        let organizer: Person?
        let attendees: [Person]?
        let attachments: [RawAttachment]?
    }

    private static func event(from raw: RawEvent, calendarID: String) -> CalendarEvent {
        let isAllDay = raw.start?.dateTime == nil && raw.start?.date != nil
        let startString = raw.start?.dateTime ?? raw.start?.date ?? ""
        let endString = raw.end?.dateTime ?? raw.end?.date ?? ""
        let organizer: String = {
            guard let person = raw.organizer else { return "" }
            let email = person.email ?? ""
            if let name = person.displayName, !name.isEmpty, !email.isEmpty {
                return "\(name) <\(email)>"
            }
            return person.displayName ?? email
        }()
        let attendees = (raw.attendees ?? []).compactMap { person -> CalendarAttendee? in
            guard let email = person.email, !email.isEmpty else { return nil }
            return CalendarAttendee(
                email: email,
                displayName: person.displayName,
                responseStatus: person.responseStatus
            )
        }
        let attachments = (raw.attachments ?? []).compactMap { att -> CalendarAttachment? in
            let title = att.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fileURL = att.fileUrl ?? ""
            guard !title.isEmpty || !fileURL.isEmpty else { return nil }
            return CalendarAttachment(
                title: title.isEmpty ? fileURL : title,
                mimeType: att.mimeType ?? "application/octet-stream",
                fileURL: fileURL
            )
        }
        return CalendarEvent(
            id: raw.id,
            calendarID: calendarID,
            summary: raw.summary ?? "",
            description: raw.description ?? "",
            location: raw.location ?? "",
            start: startString,
            end: endString,
            isAllDay: isAllDay,
            status: raw.status ?? "confirmed",
            organizer: organizer,
            attendees: attendees,
            htmlLink: raw.htmlLink.flatMap(URL.init(string:)),
            hangoutLink: raw.hangoutLink.flatMap(URL.init(string:)),
            updated: raw.updated ?? "",
            attachments: attachments
        )
    }
}
