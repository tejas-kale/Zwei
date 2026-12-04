import Foundation
import ZweiDomain

/// Read-only Gmail REST API v1 client backed by ``GmailOAuthClient`` and `URLSession`.
///
/// Only issues `GET` requests against `/gmail/v1/users/me/messages` and `/gmail/v1/users/me/threads`.
public struct HTTPGmailClient: GmailClient, Sendable {
    public let baseURL: URL
    let oauth: GmailOAuthClient
    let session: URLSession

    public init(
        oauth: GmailOAuthClient,
        baseURL: URL = URL(string: "https://gmail.googleapis.com")!,
        session: URLSession = .shared
    ) {
        self.oauth = oauth
        self.baseURL = baseURL
        self.session = session
    }

    public func accountEmail() async throws -> String {
        struct Profile: Decodable { let emailAddress: String }
        let profile = try JSONDecoder().decode(Profile.self, from: await get(path: "/gmail/v1/users/me/profile"))
        let email = profile.emailAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !email.isEmpty else { throw GmailError.apiError(0, "Google did not return an account email.") }
        return email
    }

    /// Reads all Gmail history pages since the supplied history ID without advancing any stored cursor.
    public func history(since cursor: String) async throws -> GmailHistoryPage {
        var token: String?
        var ids: [String] = []
        var seen = Set<String>()
        var latest = cursor
        repeat {
            var query = [URLQueryItem(name: "startHistoryId", value: cursor)]
            if let token { query.append(URLQueryItem(name: "pageToken", value: token)) }
            let data = try await get(path: "/gmail/v1/users/me/history", queryItems: query)
            let page = try JSONDecoder().decode(HistoryResponse.self, from: data)
            for record in page.history ?? [] {
                let refs = (record.messages ?? []) + (record.messagesAdded ?? []).map(\.message)
                    + (record.messagesDeleted ?? []).map(\.message)
                    + (record.labelsAdded ?? []).map(\.message) + (record.labelsRemoved ?? []).map(\.message)
                for ref in refs where seen.insert(ref.id).inserted { ids.append(ref.id) }
            }
            latest = page.historyId
            token = page.nextPageToken
        } while token != nil
        return GmailHistoryPage(messageIDs: ids, cursor: latest)
    }

    /// Performs an initial or incremental Watch sync. A 404 history cursor triggers a full resync.
    public func pollWatch(query: String, cursor: String?) async throws -> WatchPollBatch {
        let changes: GmailHistoryPage?
        if let cursor {
            do { changes = try await history(since: cursor) }
            catch GmailError.apiError(404, _) { changes = nil }
        } else { changes = nil }
        let nextCursor: String
        if let changes { nextCursor = changes.cursor }
        else {
            let profile = try JSONDecoder().decode(ProfileResponse.self, from: await get(path: "/gmail/v1/users/me/profile"))
            guard !profile.historyId.isEmpty else { throw GmailError.apiError(0, "Missing history ID") }
            nextCursor = profile.historyId
        }
        let changedIDs = changes.map { Set($0.messageIDs) }
        var token: String?
        var items: [ItemDraft] = []
        var visited = Set<String>()
        repeat {
            var params = [URLQueryItem(name: "maxResults", value: "500")]
            if !query.isEmpty { params.append(URLQueryItem(name: "q", value: query)) }
            if let token {
                guard visited.insert(token).inserted else { throw GmailError.apiError(0, "Repeated page token") }
                params.append(URLQueryItem(name: "pageToken", value: token))
            }
            let list = try JSONDecoder().decode(MessageListResponse.self, from: await get(path: "/gmail/v1/users/me/messages", queryItems: params))
            for ref in list.messages ?? [] where changedIDs == nil || changedIDs!.contains(ref.id) {
                let data = try await get(path: "/gmail/v1/users/me/messages/\(Self.encodePathSegment(ref.id))", queryItems: [URLQueryItem(name: "format", value: "full")])
                let raw = try JSONDecoder().decode(RawMessage.self, from: data)
                guard let version = raw.historyId, !version.isEmpty else { throw GmailError.apiError(0, "Missing message history ID") }
                let message = Self.message(from: raw)
                let text = "From: \(message.sender)\nTo: \(message.recipients.joined(separator: ", "))\nSubject: \(message.subject)\nVersion: \(version)\n\n\(message.body)"
                items.append(ItemDraft(service: .gmail, kind: .email, serviceID: message.id, title: message.subject, subtitle: message.sender, fullText: text))
            }
            token = list.nextPageToken
        } while token != nil
        return WatchPollBatch(items: items, cursor: nextCursor)
    }

    public func searchMessages(query: String, maxResults: Int = 10) async throws -> [GmailMessageSummary] {
        var queryItems = [URLQueryItem(name: "maxResults", value: String(max(1, min(maxResults, 50))))]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            queryItems.append(URLQueryItem(name: "q", value: trimmed))
        }
        let listData = try await get(path: "/gmail/v1/users/me/messages", queryItems: queryItems)
        let list = try JSONDecoder().decode(MessageListResponse.self, from: listData)
        guard let refs = list.messages, !refs.isEmpty else { return [] }

        var summaries: [GmailMessageSummary] = []
        summaries.reserveCapacity(refs.count)
        for ref in refs {
            let metaData = try await get(
                path: "/gmail/v1/users/me/messages/\(Self.encodePathSegment(ref.id))",
                queryItems: [
                    URLQueryItem(name: "format", value: "metadata"),
                    URLQueryItem(name: "metadataHeaders", value: "From"),
                    URLQueryItem(name: "metadataHeaders", value: "To"),
                    URLQueryItem(name: "metadataHeaders", value: "Subject"),
                    URLQueryItem(name: "metadataHeaders", value: "Date"),
                ])
            let raw = try JSONDecoder().decode(RawMessage.self, from: metaData)
            summaries.append(Self.summary(from: raw))
        }
        return summaries
    }

    public func readMessage(id: String) async throws -> GmailMessage {
        let data = try await get(
            path: "/gmail/v1/users/me/messages/\(Self.encodePathSegment(id))",
            queryItems: [URLQueryItem(name: "format", value: "full")])
        let raw = try JSONDecoder().decode(RawMessage.self, from: data)
        return Self.message(from: raw)
    }

    public func readThread(id: String) async throws -> GmailThread {
        let data = try await get(
            path: "/gmail/v1/users/me/threads/\(Self.encodePathSegment(id))",
            queryItems: [URLQueryItem(name: "format", value: "full")])
        let raw = try JSONDecoder().decode(RawThread.self, from: data)
        return GmailThread(id: raw.id, messages: (raw.messages ?? []).map(Self.message(from:)))
    }

    public func attachmentData(messageID: String, attachmentID: String) async throws -> Data {
        let data = try await get(
            path: "/gmail/v1/users/me/messages/\(Self.encodePathSegment(messageID))/attachments/\(Self.encodePathSegment(attachmentID))")
        let body = try JSONDecoder().decode(AttachmentResponse.self, from: data)
        guard let decoded = Self.decodeBase64URLData(body.data ?? "") else {
            throw GmailError.apiError(0, "Attachment data could not be decoded")
        }
        return decoded
    }

    private struct AttachmentResponse: Decodable {
        let data: String?
    }

    // MARK: HTTP

    private func get(path: String, queryItems: [URLQueryItem] = []) async throws -> Data {
        let token = try await oauth.validAccessToken()
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        if !queryItems.isEmpty { components.queryItems = queryItems }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = Self.extractErrorMessage(from: data) ?? "Request failed"
            throw GmailError.apiError(status, detail)
        }
        return data
    }

    private static func encodePathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = object["error"] as? [String: Any],
            let message = error["message"] as? String
        else { return nil }
        return message
    }

    // MARK: Wire decoding

    private struct HistoryResponse: Decodable {
        struct Ref: Decodable { let id: String }
        struct Change: Decodable { let message: Ref }
        struct Record: Decodable {
            let messages: [Ref]?
            let messagesAdded: [Change]?
            let messagesDeleted: [Change]?
            let labelsAdded: [Change]?
            let labelsRemoved: [Change]?
        }
        let history: [Record]?
        let historyId: String
        let nextPageToken: String?
    }

    private struct ProfileResponse: Decodable { let historyId: String }

    private struct MessageListResponse: Decodable {
        struct Ref: Decodable {
            let id: String
            let threadId: String
        }
        let messages: [Ref]?
        let nextPageToken: String?
    }

    private struct RawThread: Decodable {
        let id: String
        let messages: [RawMessage]?
    }

    private struct RawMessage: Decodable {
        let id: String
        let threadId: String
        let historyId: String?
        let labelIds: [String]?
        let snippet: String?
        let payload: Payload?
    }

    private struct Payload: Decodable {
        struct Header: Decodable {
            let name: String
            let value: String
        }
        struct Body: Decodable {
            let data: String?
            let attachmentId: String?
            let size: Int?
        }
        let filename: String?
        let mimeType: String?
        let headers: [Header]?
        let body: Body?
        let parts: [Payload]?
    }

    private static func header(_ name: String, in payload: Payload?) -> String {
        payload?.headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value ?? ""
    }

    private static func summary(from raw: RawMessage) -> GmailMessageSummary {
        GmailMessageSummary(
            id: raw.id,
            threadID: raw.threadId,
            sender: header("From", in: raw.payload),
            recipients: header("To", in: raw.payload),
            subject: header("Subject", in: raw.payload),
            date: header("Date", in: raw.payload),
            snippet: raw.snippet ?? "",
            labelIDs: raw.labelIds ?? [])
    }

    private static func message(from raw: RawMessage) -> GmailMessage {
        let toHeader = header("To", in: raw.payload)
        let recipients = toHeader.isEmpty ? [] : toHeader.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let body = extractBody(from: raw.payload) ?? raw.snippet ?? ""
        let attachments = extractAttachments(from: raw.payload)
        return GmailMessage(
            id: raw.id,
            threadID: raw.threadId,
            sender: header("From", in: raw.payload),
            recipients: recipients,
            subject: header("Subject", in: raw.payload),
            date: header("Date", in: raw.payload),
            snippet: raw.snippet ?? "",
            body: body,
            attachments: attachments)
    }

    private static func extractAttachments(from payload: Payload?) -> [GmailAttachment] {
        guard let payload else { return [] }
        var result: [GmailAttachment] = []
        if let filename = payload.filename?.trimmingCharacters(in: .whitespacesAndNewlines), !filename.isEmpty {
            result.append(
                GmailAttachment(
                    name: filename,
                    mimeType: payload.mimeType ?? "application/octet-stream",
                    sizeBytes: payload.body?.size,
                    attachmentID: payload.body?.attachmentId ?? ""
                ))
        }
        for part in payload.parts ?? [] {
            result.append(contentsOf: extractAttachments(from: part))
        }
        return result
    }

    private static func extractBody(from payload: Payload?) -> String? {
        guard let payload else { return nil }
        if let plain = findBody(in: payload, mimeType: "text/plain") { return plain }
        if let html = findBody(in: payload, mimeType: "text/html") { return stripHTMLTags(html) }
        if let data = payload.body?.data { return decodeBase64URL(data) }
        return nil
    }

    private static func findBody(in payload: Payload, mimeType: String) -> String? {
        if payload.mimeType?.lowercased() == mimeType, let data = payload.body?.data {
            return decodeBase64URL(data)
        }
        for part in payload.parts ?? [] {
            if let found = findBody(in: part, mimeType: mimeType) { return found }
        }
        return nil
    }

    static func decodeBase64URL(_ encoded: String) -> String? {
        decodeBase64URLData(encoded).map { String(decoding: $0, as: UTF8.self) }
    }

    static func decodeBase64URLData(_ encoded: String) -> Data? {
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func stripHTMLTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
