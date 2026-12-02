import Foundation
import Synchronization
import ZweiDomain

// MARK: - Gmail Write Client

public struct GmailWriteReceipt: Hashable, Sendable {
    public var messageID: String
    public var url: URL?
    public var previousLabels: [String]
    public var currentLabels: [String]

    public init(messageID: String, url: URL? = nil, previousLabels: [String] = [], currentLabels: [String] = []) {
        self.messageID = messageID
        self.url = url
        self.previousLabels = previousLabels
        self.currentLabels = currentLabels
    }
}

public protocol GmailWriteClient: Sendable {
    func modifyLabels(
        messageID: String,
        addLabelIDs: [String],
        removeLabelIDs: [String]
    ) async throws -> GmailWriteReceipt

    func sendMessage(
        to: String,
        subject: String,
        body: String,
        replyToMessageID: String?,
        threadID: String?
    ) async throws -> GmailWriteReceipt

    func fetchMessageFingerprint(id: String) async throws -> String
}

extension HTTPGmailClient: GmailWriteClient {
    public func modifyLabels(
        messageID: String,
        addLabelIDs: [String],
        removeLabelIDs: [String]
    ) async throws -> GmailWriteReceipt {
        let token = try await oauth.validAccessToken(requiring: GmailOAuth.gmailModifyScope)
        let previousLabels = (try? await fetchMessageLabels(id: messageID, token: token)) ?? []
        let encodedID = messageID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageID
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/gmail/v1/users/me/messages/\(encodedID)/modify"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload: [String: [String]] = [
            "addLabelIds": addLabelIDs,
            "removeLabelIds": removeLabelIDs,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GmailError.apiError(status, String(decoding: data, as: UTF8.self))
        }
        struct ModifyResponse: Decodable { let id: String; let labelIds: [String]? }
        let decoded = try JSONDecoder().decode(ModifyResponse.self, from: data)
        return GmailWriteReceipt(
            messageID: decoded.id,
            url: URL(string: "https://mail.google.com/mail/u/0/#all/\(encodedID)"),
            previousLabels: previousLabels,
            currentLabels: decoded.labelIds ?? []
        )
    }

    public func sendMessage(
        to: String,
        subject: String,
        body: String,
        replyToMessageID: String? = nil,
        threadID: String? = nil
    ) async throws -> GmailWriteReceipt {
        let token = try await oauth.validAccessToken(requiring: GmailOAuth.gmailSendScope)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/gmail/v1/users/me/messages/send"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let mime = Self.mimeMessage(to: to, subject: subject, body: body, inReplyTo: replyToMessageID)
        let rawEncoded = Data(mime.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var bodyObj: [String: String] = ["raw": rawEncoded]
        if let threadID, !threadID.isEmpty {
            bodyObj["threadId"] = threadID
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GmailError.apiError(status, String(decoding: data, as: UTF8.self))
        }
        struct SendResponse: Decodable { let id: String }
        let decoded = try JSONDecoder().decode(SendResponse.self, from: data)
        let encodedID = decoded.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decoded.id
        return GmailWriteReceipt(
            messageID: decoded.id,
            url: URL(string: "https://mail.google.com/mail/u/0/#sent/\(encodedID)")
        )
    }

    /// The RFC 5322 message Zwei sends: header values cannot break onto new header lines, and a non-ASCII subject
    /// is encoded (RFC 2047).
    public static func mimeMessage(to: String, subject: String, body: String, inReplyTo: String? = nil) -> String {
        func oneLine(_ value: String) -> String {
            value.components(separatedBy: .newlines).joined(separator: " ")
        }
        let cleanSubject = oneLine(subject)
        let encodedSubject =
            cleanSubject.allSatisfy(\.isASCII)
            ? cleanSubject : "=?UTF-8?B?\(Data(cleanSubject.utf8).base64EncodedString())?="
        var headers = [
            "To: \(oneLine(to))", "Subject: \(encodedSubject)", "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=UTF-8",
        ]
        if let inReplyTo, !inReplyTo.isEmpty {
            headers.append("In-Reply-To: \(oneLine(inReplyTo))")
            headers.append("References: \(oneLine(inReplyTo))")
        }
        return headers.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    public func fetchMessageFingerprint(id: String) async throws -> String {
        let token = try await oauth.validAccessToken()
        let labels = try await fetchMessageLabels(id: id, token: token)
        return "gmail:\(id):labels=\(labels.sorted().joined(separator: ","))"
    }

    private func fetchMessageLabels(id: String, token: String) async throws -> [String] {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/gmail/v1/users/me/messages/\(encodedID)"
        components.queryItems = [URLQueryItem(name: "format", value: "minimal")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GmailError.apiError(status, String(decoding: data, as: UTF8.self))
        }
        struct MinimalMessage: Decodable { let labelIds: [String]? }
        return try JSONDecoder().decode(MinimalMessage.self, from: data).labelIds ?? []
    }
}

/// In-memory fake ``GmailWriteClient`` for tests.
public final class FakeGmailWriteClient: GmailWriteClient, Sendable {
    public struct SentMail: Hashable, Sendable {
        public var id: String
        public var to: String
        public var subject: String
        public var body: String
    }

    public struct LabelChange: Hashable, Sendable {
        public var messageID: String
        public var added: [String]
        public var removed: [String]
    }

    private struct State {
        var labelsByMessage: [String: Set<String>] = [:]
        var sent: [SentMail] = []
        var labelChanges: [LabelChange] = []
        var nextSentNumber: Int = 1
        var failingMessageIDs: Set<String> = []
        var failSend: Bool = false
    }

    private let state: Mutex<State>

    public init(labelsByMessage: [String: [String]] = [:]) {
        var initial = State()
        for (id, labels) in labelsByMessage {
            initial.labelsByMessage[id] = Set(labels)
        }
        self.state = Mutex(initial)
    }

    public var sentMessages: [SentMail] { state.withLock { $0.sent } }
    public var labelChanges: [LabelChange] { state.withLock { $0.labelChanges } }

    public func labels(for messageID: String) -> Set<String> {
        state.withLock { $0.labelsByMessage[messageID] ?? [] }
    }

    public func setLabels(_ labels: [String], for messageID: String) {
        state.withLock { $0.labelsByMessage[messageID] = Set(labels) }
    }

    public func setFailing(messageID: String, shouldFail: Bool) {
        state.withLock { s in
            if shouldFail { s.failingMessageIDs.insert(messageID) }
            else { s.failingMessageIDs.remove(messageID) }
        }
    }

    public func setFailSend(_ shouldFail: Bool) {
        state.withLock { $0.failSend = shouldFail }
    }

    public func modifyLabels(
        messageID: String,
        addLabelIDs: [String],
        removeLabelIDs: [String]
    ) async throws -> GmailWriteReceipt {
        try state.withLock { s in
            if s.failingMessageIDs.contains(messageID) {
                throw GmailError.apiError(503, "Simulated Gmail failure for \(messageID)")
            }
            let prev = Array(s.labelsByMessage[messageID] ?? ["INBOX", "UNREAD"]).sorted()
            var next = Set(prev)
            next.formUnion(addLabelIDs)
            next.subtract(removeLabelIDs)
            s.labelsByMessage[messageID] = next
            s.labelChanges.append(LabelChange(messageID: messageID, added: addLabelIDs, removed: removeLabelIDs))
            return GmailWriteReceipt(
                messageID: messageID,
                url: URL(string: "https://mail.google.com/mail/u/0/#all/\(messageID)"),
                previousLabels: prev,
                currentLabels: Array(next).sorted()
            )
        }
    }

    public func sendMessage(
        to: String,
        subject: String,
        body: String,
        replyToMessageID: String?,
        threadID: String?
    ) async throws -> GmailWriteReceipt {
        try state.withLock { s in
            if s.failSend {
                throw GmailError.apiError(503, "Simulated Gmail send failure")
            }
            let id = "sent-\(s.nextSentNumber)"
            s.nextSentNumber += 1
            s.sent.append(SentMail(id: id, to: to, subject: subject, body: body))
            return GmailWriteReceipt(
                messageID: id,
                url: URL(string: "https://mail.google.com/mail/u/0/#sent/\(id)")
            )
        }
    }

    public func fetchMessageFingerprint(id: String) async throws -> String {
        state.withLock { s in
            let labels = (s.labelsByMessage[id] ?? ["INBOX", "UNREAD"]).sorted().joined(separator: ",")
            return "gmail:\(id):labels=\(labels)"
        }
    }
}

// MARK: - Google Calendar Write Client

public struct CalendarWriteReceipt: Hashable, Sendable {
    public var eventID: String
    public var calendarID: String
    public var summary: String
    public var previousStart: String?
    public var previousEnd: String?
    public var newStart: String
    public var newEnd: String
    public var url: URL?

    public init(
        eventID: String,
        calendarID: String = "primary",
        summary: String,
        previousStart: String? = nil,
        previousEnd: String? = nil,
        newStart: String,
        newEnd: String,
        url: URL? = nil
    ) {
        self.eventID = eventID
        self.calendarID = calendarID
        self.summary = summary
        self.previousStart = previousStart
        self.previousEnd = previousEnd
        self.newStart = newStart
        self.newEnd = newEnd
        self.url = url
    }
}

public protocol CalendarWriteClient: Sendable {
    func moveEvent(
        calendarID: String,
        eventID: String,
        newStart: String,
        newEnd: String
    ) async throws -> CalendarWriteReceipt

    func createEvent(
        calendarID: String,
        summary: String,
        start: String,
        end: String,
        description: String?,
        location: String?
    ) async throws -> CalendarWriteReceipt

    func deleteEvent(calendarID: String, eventID: String) async throws

    func fetchEventFingerprint(calendarID: String, eventID: String) async throws -> String
}

extension HTTPCalendarClient: CalendarWriteClient {
    public func moveEvent(
        calendarID: String,
        eventID: String,
        newStart: String,
        newEnd: String
    ) async throws -> CalendarWriteReceipt {
        let existing = try await getEvent(calendarID: calendarID, eventID: eventID)
        let token = try await writeAccessToken()
        let calSeg = Self.encodeWriteSegment(calendarID)
        let evtSeg = Self.encodeWriteSegment(eventID)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/calendar/v3/calendars/\(calSeg)/events/\(evtSeg)"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "PATCH"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "start": existing.isAllDay ? ["date": newStart] : ["dateTime": newStart],
            "end": existing.isAllDay ? ["date": newEnd] : ["dateTime": newEnd],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CalendarError.apiError(status, String(decoding: data, as: UTF8.self))
        }
        struct PatchResponse: Decodable { let id: String; let htmlLink: String?; let summary: String? }
        let decoded = try JSONDecoder().decode(PatchResponse.self, from: data)
        return CalendarWriteReceipt(
            eventID: decoded.id,
            calendarID: calendarID,
            summary: decoded.summary ?? existing.summary,
            previousStart: existing.start,
            previousEnd: existing.end,
            newStart: newStart,
            newEnd: newEnd,
            url: decoded.htmlLink.flatMap(URL.init(string:)) ?? existing.htmlLink
        )
    }

    public func createEvent(
        calendarID: String,
        summary: String,
        start: String,
        end: String,
        description: String?,
        location: String?
    ) async throws -> CalendarWriteReceipt {
        let token = try await writeAccessToken()
        let calSeg = Self.encodeWriteSegment(calendarID)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/calendar/v3/calendars/\(calSeg)/events"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let isAllDay = !start.contains("T")
        var body: [String: Any] = [
            "summary": summary,
            "start": isAllDay ? ["date": start] : ["dateTime": start],
            "end": isAllDay ? ["date": end] : ["dateTime": end],
        ]
        if let description, !description.isEmpty { body["description"] = description }
        if let location, !location.isEmpty { body["location"] = location }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CalendarError.apiError(status, String(decoding: data, as: UTF8.self))
        }
        struct CreateResponse: Decodable { let id: String; let htmlLink: String? }
        let decoded = try JSONDecoder().decode(CreateResponse.self, from: data)
        return CalendarWriteReceipt(
            eventID: decoded.id,
            calendarID: calendarID,
            summary: summary,
            newStart: start,
            newEnd: end,
            url: decoded.htmlLink.flatMap(URL.init(string:))
        )
    }

    public func deleteEvent(calendarID: String, eventID: String) async throws {
        let token = try await writeAccessToken()
        let calSeg = Self.encodeWriteSegment(calendarID)
        let evtSeg = Self.encodeWriteSegment(eventID)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/calendar/v3/calendars/\(calSeg)/events/\(evtSeg)"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) || status == 204 else {
            throw CalendarError.apiError(status, String(decoding: data, as: UTF8.self))
        }
    }

    public func fetchEventFingerprint(calendarID: String, eventID: String) async throws -> String {
        let event = try await getEvent(calendarID: calendarID, eventID: eventID)
        return "calendar:\(calendarID):\(event.id):\(event.start):\(event.end):\(event.summary):\(event.updated)"
    }

    private func writeAccessToken() async throws -> String {
        do {
            return try await oauth.validAccessToken(requiring: GmailOAuth.calendarEventsScope)
        } catch GmailError.notConnected {
            throw CalendarError.notConnected
        } catch GmailError.missingScope {
            throw CalendarError.reconsentRequired
        }
    }

    private static func encodeWriteSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}

/// In-memory fake ``CalendarWriteClient`` for tests.
public final class FakeCalendarWriteClient: CalendarWriteClient, Sendable {
    private struct State {
        var events: [String: CalendarEvent] = [:]
        var movedEventIDs: [String] = []
        var createdEventIDs: [String] = []
        var deletedEventIDs: [String] = []
        var failingEventIDs: Set<String> = []
        var nextID: Int = 1
    }

    private let state: Mutex<State>

    public init(events: [CalendarEvent] = []) {
        var initial = State()
        for event in events {
            initial.events[event.id] = event
        }
        self.state = Mutex(initial)
    }

    public var movedEventIDs: [String] { state.withLock { $0.movedEventIDs } }
    public var createdEventIDs: [String] { state.withLock { $0.createdEventIDs } }
    public var deletedEventIDs: [String] { state.withLock { $0.deletedEventIDs } }

    public func event(id: String) -> CalendarEvent? {
        state.withLock { $0.events[id] }
    }

    public func upsert(_ event: CalendarEvent) {
        state.withLock { $0.events[event.id] = event }
    }

    public func setFailing(eventID: String, shouldFail: Bool) {
        state.withLock { s in
            if shouldFail { s.failingEventIDs.insert(eventID) }
            else { s.failingEventIDs.remove(eventID) }
        }
    }

    public func moveEvent(
        calendarID: String,
        eventID: String,
        newStart: String,
        newEnd: String
    ) async throws -> CalendarWriteReceipt {
        try state.withLock { s in
            if s.failingEventIDs.contains(eventID) {
                throw CalendarError.apiError(503, "Simulated Calendar failure for \(eventID)")
            }
            guard var event = s.events[eventID] else { throw CalendarError.eventNotFound(eventID) }
            let prevStart = event.start
            let prevEnd = event.end
            event.start = newStart
            event.end = newEnd
            s.events[eventID] = event
            s.movedEventIDs.append(eventID)
            return CalendarWriteReceipt(
                eventID: eventID,
                calendarID: calendarID,
                summary: event.summary,
                previousStart: prevStart,
                previousEnd: prevEnd,
                newStart: newStart,
                newEnd: newEnd,
                url: event.htmlLink ?? URL(string: "https://calendar.google.com/calendar/event?eid=\(eventID)")
            )
        }
    }

    public func createEvent(
        calendarID: String,
        summary: String,
        start: String,
        end: String,
        description: String?,
        location: String?
    ) async throws -> CalendarWriteReceipt {
        state.withLock { s in
            let id = "cal-created-\(s.nextID)"
            s.nextID += 1
            let url = URL(string: "https://calendar.google.com/calendar/event?eid=\(id)")
            let event = CalendarEvent(
                id: id, calendarID: calendarID, summary: summary, description: description ?? "",
                location: location ?? "", start: start, end: end, htmlLink: url)
            s.events[id] = event
            s.createdEventIDs.append(id)
            return CalendarWriteReceipt(
                eventID: id, calendarID: calendarID, summary: summary, newStart: start, newEnd: end, url: url)
        }
    }

    public func deleteEvent(calendarID: String, eventID: String) async throws {
        try state.withLock { s in
            if s.failingEventIDs.contains(eventID) {
                throw CalendarError.apiError(503, "Simulated Calendar delete failure")
            }
            guard s.events.removeValue(forKey: eventID) != nil else {
                throw CalendarError.eventNotFound(eventID)
            }
            s.deletedEventIDs.append(eventID)
        }
    }

    public func fetchEventFingerprint(calendarID: String, eventID: String) async throws -> String {
        try state.withLock { s in
            guard let event = s.events[eventID] else { throw CalendarError.eventNotFound(eventID) }
            return "calendar:\(calendarID):\(event.id):\(event.start):\(event.end):\(event.summary):\(event.updated)"
        }
    }
}

// MARK: - GitHub Write Client

public struct GitHubWriteReceipt: Hashable, Sendable {
    public var url: URL?
    public var previousLabels: [String]
    public var currentLabels: [String]
    public var state: String?

    public init(url: URL? = nil, previousLabels: [String] = [], currentLabels: [String] = [], state: String? = nil) {
        self.url = url
        self.previousLabels = previousLabels
        self.currentLabels = currentLabels
        self.state = state
    }
}

public protocol GitHubWriteClient: Sendable {
    func addIssueComment(owner: String, repo: String, number: Int, body: String) async throws -> GitHubWriteReceipt
    func setIssueLabels(owner: String, repo: String, number: Int, labels: [String]) async throws -> GitHubWriteReceipt
    func updateIssueState(owner: String, repo: String, number: Int, state: String) async throws -> GitHubWriteReceipt
    func fetchIssueFingerprint(owner: String, repo: String, number: Int) async throws -> String
}

extension LiveGitHubClient: GitHubWriteClient {
    public func addIssueComment(owner: String, repo: String, number: Int, body: String) async throws -> GitHubWriteReceipt {
        let data = try await sendJSON(
            method: "POST",
            path: "repos/\(encode(owner))/\(encode(repo))/issues/\(number)/comments",
            body: ["body": body]
        )
        struct CommentResp: Decodable { let html_url: URL? }
        let decoded = try JSONDecoder().decode(CommentResp.self, from: data)
        return GitHubWriteReceipt(url: decoded.html_url)
    }

    public func setIssueLabels(owner: String, repo: String, number: Int, labels: [String]) async throws -> GitHubWriteReceipt {
        let existing = try await getIssue(owner: owner, repo: repo, number: number)
        _ = try await sendJSON(
            method: "PUT",
            path: "repos/\(encode(owner))/\(encode(repo))/issues/\(number)/labels",
            body: ["labels": labels]
        )
        return GitHubWriteReceipt(
            url: existing.htmlURL,
            previousLabels: existing.labels,
            currentLabels: labels
        )
    }

    public func updateIssueState(owner: String, repo: String, number: Int, state: String) async throws -> GitHubWriteReceipt {
        let data = try await sendJSON(
            method: "PATCH",
            path: "repos/\(encode(owner))/\(encode(repo))/issues/\(number)",
            body: ["state": state]
        )
        struct IssueResp: Decodable { let html_url: URL?; let state: String? }
        let decoded = try JSONDecoder().decode(IssueResp.self, from: data)
        return GitHubWriteReceipt(url: decoded.html_url, state: decoded.state)
    }

    public func fetchIssueFingerprint(owner: String, repo: String, number: Int) async throws -> String {
        let issue = try await getIssue(owner: owner, repo: repo, number: number)
        return "github:\(owner)/\(repo)#\(number):state=\(issue.state):labels=\(issue.labels.sorted().joined(separator: ",")):updated=\(issue.updatedAt ?? "")"
    }

    private func encode(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
    }

    private func sendJSON(method: String, path: String, body: [String: Any]) async throws -> Data {
        guard let token = try await tokenStore.load(), !token.isEmpty else {
            throw GitHubClientError.notConnected
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Zwei", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw GitHubClientError.httpError(statusCode: response.statusCode, detail: String(decoding: data, as: UTF8.self))
        }
        return data
    }
}

/// In-memory fake ``GitHubWriteClient`` for tests.
public final class FakeGitHubWriteClient: GitHubWriteClient, Sendable {
    public struct CommentCall: Hashable, Sendable {
        public var repo: String
        public var number: Int
        public var body: String
    }

    private struct State {
        var issues: [String: GitHubIssue] = [:]
        var comments: [CommentCall] = []
        var failingKeys: Set<String> = []
    }

    private let state: Mutex<State>

    public init(issues: [GitHubIssue] = []) {
        var initial = State()
        for issue in issues {
            let key = "\(issue.repository ?? "")#\(issue.number)"
            initial.issues[key] = issue
        }
        self.state = Mutex(initial)
    }

    public var recordedComments: [CommentCall] { state.withLock { $0.comments } }

    public func issue(repo: String, number: Int) -> GitHubIssue? {
        state.withLock { $0.issues["\(repo)#\(number)"] }
    }

    public func upsert(_ issue: GitHubIssue) {
        state.withLock { $0.issues["\(issue.repository ?? "")#\(issue.number)"] = issue }
    }

    public func setFailing(repo: String, number: Int, shouldFail: Bool) {
        state.withLock { s in
            let key = "\(repo)#\(number)"
            if shouldFail { s.failingKeys.insert(key) } else { s.failingKeys.remove(key) }
        }
    }

    public func addIssueComment(owner: String, repo: String, number: Int, body: String) async throws -> GitHubWriteReceipt {
        let fullRepo = "\(owner)/\(repo)"
        return try state.withLock { s in
            let key = "\(fullRepo)#\(number)"
            if s.failingKeys.contains(key) {
                throw GitHubClientError.httpError(statusCode: 503, detail: "Simulated GitHub failure")
            }
            s.comments.append(CommentCall(repo: fullRepo, number: number, body: body))
            let url = URL(string: "https://github.com/\(fullRepo)/issues/\(number)#issuecomment-\(s.comments.count)")
            return GitHubWriteReceipt(url: url)
        }
    }

    public func setIssueLabels(owner: String, repo: String, number: Int, labels: [String]) async throws -> GitHubWriteReceipt {
        let fullRepo = "\(owner)/\(repo)"
        return try state.withLock { s in
            let key = "\(fullRepo)#\(number)"
            if s.failingKeys.contains(key) {
                throw GitHubClientError.httpError(statusCode: 503, detail: "Simulated GitHub failure")
            }
            let existing = s.issues[key]
            let prev = existing?.labels ?? []
            let url = existing?.htmlURL ?? URL(string: "https://github.com/\(fullRepo)/issues/\(number)")!
            s.issues[key] = GitHubIssue(
                number: number,
                title: existing?.title ?? "Issue #\(number)",
                state: existing?.state ?? "open",
                isPullRequest: existing?.isPullRequest ?? false,
                author: existing?.author ?? "user",
                repository: fullRepo,
                labels: labels,
                body: existing?.body,
                updatedAt: existing?.updatedAt,
                htmlURL: url,
                comments: existing?.comments ?? []
            )
            return GitHubWriteReceipt(url: url, previousLabels: prev, currentLabels: labels)
        }
    }

    public func updateIssueState(owner: String, repo: String, number: Int, state newState: String) async throws -> GitHubWriteReceipt {
        let fullRepo = "\(owner)/\(repo)"
        return try state.withLock { s in
            let key = "\(fullRepo)#\(number)"
            if s.failingKeys.contains(key) {
                throw GitHubClientError.httpError(statusCode: 503, detail: "Simulated GitHub failure")
            }
            let existing = s.issues[key]
            let url = existing?.htmlURL ?? URL(string: "https://github.com/\(fullRepo)/issues/\(number)")!
            s.issues[key] = GitHubIssue(
                number: number,
                title: existing?.title ?? "Issue #\(number)",
                state: newState,
                isPullRequest: existing?.isPullRequest ?? false,
                author: existing?.author ?? "user",
                repository: fullRepo,
                labels: existing?.labels ?? [],
                body: existing?.body,
                updatedAt: existing?.updatedAt,
                htmlURL: url,
                comments: existing?.comments ?? []
            )
            return GitHubWriteReceipt(url: url, state: newState)
        }
    }

    public func fetchIssueFingerprint(owner: String, repo: String, number: Int) async throws -> String {
        let key = "\(owner)/\(repo)#\(number)"
        return state.withLock { s in
            let issue = s.issues[key]
            return "github:\(key):state=\(issue?.state ?? "open"):labels=\((issue?.labels ?? []).sorted().joined(separator: ",")):updated=\(issue?.updatedAt ?? "")"
        }
    }
}

// MARK: - X Write Client

public struct XWriteReceipt: Hashable, Sendable {
    public var postID: String
    public var url: URL?

    public init(postID: String, url: URL? = nil) {
        self.postID = postID
        self.url = url
    }
}

public protocol XWriteClient: Sendable {
    func createPost(text: String, replyToPostID: String?) async throws -> XWriteReceipt
    func bookmarkPost(postID: String) async throws -> XWriteReceipt
    func removeBookmark(postID: String) async throws -> XWriteReceipt
    func fetchPostFingerprint(postID: String) async throws -> String
}

extension LiveXClient: XWriteClient {
    public func createPost(text: String, replyToPostID: String?) async throws -> XWriteReceipt {
        var payload: [String: Any] = ["text": text]
        if let replyToPostID, !replyToPostID.isEmpty {
            payload["reply"] = ["in_reply_to_tweet_id": replyToPostID]
        }
        let data = try await sendJSON(method: "POST", path: "tweets", body: payload)
        struct CreateResp: Decodable { struct DataObj: Decodable { let id: String }; let data: DataObj }
        let decoded = try JSONDecoder().decode(CreateResp.self, from: data)
        return XWriteReceipt(
            postID: decoded.data.id,
            url: URL(string: "https://x.com/i/status/\(decoded.data.id)")
        )
    }

    public func bookmarkPost(postID: String) async throws -> XWriteReceipt {
        let userID = try await fetchAuthenticatedUserID()
        _ = try await sendJSON(method: "POST", path: "users/\(userID)/bookmarks", body: ["tweet_id": postID])
        return XWriteReceipt(postID: postID, url: URL(string: "https://x.com/i/status/\(postID)"))
    }

    public func removeBookmark(postID: String) async throws -> XWriteReceipt {
        let userID = try await fetchAuthenticatedUserID()
        _ = try await sendJSON(method: "DELETE", path: "users/\(userID)/bookmarks/\(postID)", body: nil)
        return XWriteReceipt(postID: postID, url: URL(string: "https://x.com/i/status/\(postID)"))
    }

    public func fetchPostFingerprint(postID: String) async throws -> String {
        "x:\(postID)"
    }

    private func fetchAuthenticatedUserID() async throws -> String {
        guard let oauth = oauthProvider() else { throw XClientError.notConnected }
        let token = try await oauth.validAccessToken()
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("users/me"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw XClientError.httpError(statusCode: response.statusCode, detail: String(decoding: data, as: UTF8.self))
        }
        struct MeResp: Decodable { struct DataObj: Decodable { let id: String }; let data: DataObj }
        return try JSONDecoder().decode(MeResp.self, from: data).data.id
    }

    private func sendJSON(method: String, path: String, body: [String: Any]?) async throws -> Data {
        guard let oauth = oauthProvider() else { throw XClientError.notConnected }
        let token: String
        do {
            token = try await oauth.validAccessToken()
        } catch XOAuthError.notConnected {
            throw XClientError.notConnected
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw XClientError.httpError(statusCode: response.statusCode, detail: String(decoding: data, as: UTF8.self))
        }
        return data
    }
}

/// In-memory fake ``XWriteClient`` for tests.
public final class FakeXWriteClient: XWriteClient, Sendable {
    private struct State {
        var posts: [XPost] = []
        var bookmarkedIDs: Set<String> = []
        var nextPostNumber: Int = 1
        var failPost: Bool = false
        var failingPostIDs: Set<String> = []
    }

    private let state: Mutex<State>

    public init(bookmarkedIDs: Set<String> = []) {
        self.state = Mutex(State(bookmarkedIDs: bookmarkedIDs))
    }

    public var createdPosts: [XPost] { state.withLock { $0.posts } }
    public var bookmarkedIDs: Set<String> { state.withLock { $0.bookmarkedIDs } }

    public func setFailPost(_ shouldFail: Bool) {
        state.withLock { $0.failPost = shouldFail }
    }

    public func setFailing(postID: String, shouldFail: Bool) {
        state.withLock { s in
            if shouldFail { s.failingPostIDs.insert(postID) } else { s.failingPostIDs.remove(postID) }
        }
    }

    public func createPost(text: String, replyToPostID: String?) async throws -> XWriteReceipt {
        try state.withLock { s in
            if s.failPost {
                throw XClientError.httpError(statusCode: 503, detail: "Simulated X post failure")
            }
            let id = "x-post-\(s.nextPostNumber)"
            s.nextPostNumber += 1
            let post = XPost(id: id, text: text, authorUsername: "me")
            s.posts.append(post)
            return XWriteReceipt(postID: id, url: post.canonicalURL)
        }
    }

    public func bookmarkPost(postID: String) async throws -> XWriteReceipt {
        try state.withLock { s in
            if s.failingPostIDs.contains(postID) {
                throw XClientError.httpError(statusCode: 503, detail: "Simulated X bookmark failure")
            }
            s.bookmarkedIDs.insert(postID)
            return XWriteReceipt(postID: postID, url: URL(string: "https://x.com/i/status/\(postID)"))
        }
    }

    public func removeBookmark(postID: String) async throws -> XWriteReceipt {
        try state.withLock { s in
            if s.failingPostIDs.contains(postID) {
                throw XClientError.httpError(statusCode: 503, detail: "Simulated X unbookmark failure")
            }
            s.bookmarkedIDs.remove(postID)
            return XWriteReceipt(postID: postID, url: URL(string: "https://x.com/i/status/\(postID)"))
        }
    }

    public func fetchPostFingerprint(postID: String) async throws -> String {
        state.withLock { s in
            "x:\(postID):bookmarked=\(s.bookmarkedIDs.contains(postID))"
        }
    }
}
