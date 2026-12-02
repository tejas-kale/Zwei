import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

/// Wire-level tests for `HTTPGmailClient` against a mocked Gmail REST API v1.
@Suite struct GmailClientTests {
    static func makeOAuthClient(token: String = "ya29.test-token") async throws -> GmailOAuthClient {
        let store = InMemoryGmailTokenStore(
            tokens: GmailTokens(
                accessToken: token,
                refreshToken: "1//refresh",
                expiresAt: Date().addingTimeInterval(3600),
                scope: GmailOAuth.readOnlyScope))
        return GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: "test-client.apps.googleusercontent.com"),
            tokenStore: store)
    }

    @Test func watchBootstrapAndExpiredHistoryResyncWithServiceQuery() async throws {
        let server = MockGmailServer()
        server.route("/gmail/v1/users/me/profile") { _ in (200, ["historyId": "200"]) }
        server.route("/gmail/v1/users/me/history") { _ in (404, ["error": ["message": "History expired"]]) }
        server.route("/gmail/v1/users/me/messages") { request in
            #expect(request.query?.contains("from%3Aanna") == true || request.query?.contains("from:anna") == true)
            return (200, ["messages": [["id": "m1", "threadId": "t1"]]])
        }
        server.route("/gmail/v1/users/me/messages/m1") { _ in
            (200, ["id": "m1", "threadId": "t1", "historyId": "199", "snippet": "Hello", "payload": ["headers": [["name": "Subject", "value": "Hi"]]]])
        }
        let client = HTTPGmailClient(oauth: try await Self.makeOAuthClient(), session: server.session)
        let first = try await client.pollWatch(query: "from:anna", cursor: nil)
        #expect(first.cursor == "200")
        #expect(first.items.map(\.title) == ["Hi"])
        let recovered = try await client.pollWatch(query: "from:anna", cursor: "expired")
        #expect(recovered.cursor == "200")
        #expect(recovered.items.map(\.serviceID) == ["m1"])
    }

    @Test func historyPollFollowsAllPagesAndReturnsTheLatestCursor() async throws {
        let server = MockGmailServer()
        server.route("/gmail/v1/users/me/history") { request in
            if request.query?.contains("pageToken=next") == true {
                return (200, ["history": [["messagesAdded": [["message": ["id": "m2", "threadId": "t2"]]]]], "historyId": "103"])
            }
            return (200, ["history": [["messagesAdded": [["message": ["id": "m1", "threadId": "t1"]]]]], "nextPageToken": "next", "historyId": "102"])
        }
        let client = HTTPGmailClient(oauth: try await Self.makeOAuthClient(), session: server.session)
        let page = try await client.history(since: "100")
        #expect(page.messageIDs == ["m1", "m2"])
        #expect(page.cursor == "103")
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { $0.query?.contains("startHistoryId=100") == true })
    }

    @Test func httpClientSearchesAndParsesMetadata() async throws {
        let server = MockGmailServer()
        server.route("/gmail/v1/users/me/messages") { _ in
            (
                200,
                [
                    "messages": [
                        ["id": "msg-1", "threadId": "thr-1"],
                    ]
                ])
        }
        server.route("/gmail/v1/users/me/messages/msg-1") { _ in
            (
                200,
                [
                    "id": "msg-1",
                    "threadId": "thr-1",
                    "snippet": "Rent increases next month.",
                    "payload": [
                        "headers": [
                            ["name": "From", "value": "Landlord <landlord@example.com>"],
                            ["name": "Subject", "value": "Lease update"],
                            ["name": "Date", "value": "Mon, 12 May 2026 09:15:00 +0200"],
                        ]
                    ],
                ])
        }

        let oauth = try await Self.makeOAuthClient()
        let client = HTTPGmailClient(oauth: oauth, session: server.session)
        let results = try await client.searchMessages(query: "from:landlord", maxResults: 10)

        #expect(results.count == 1)
        let first = try #require(results.first)
        #expect(first.id == "msg-1")
        #expect(first.threadID == "thr-1")
        #expect(first.sender == "Landlord <landlord@example.com>")
        #expect(first.subject == "Lease update")
        #expect(first.date == "Mon, 12 May 2026 09:15:00 +0200")
        #expect(first.snippet == "Rent increases next month.")

        // Only GET requests, always carrying the Bearer token.
        #expect(server.requests.allSatisfy { $0.method == "GET" })
        #expect(server.requests.allSatisfy { $0.authorization == "Bearer ya29.test-token" })
        #expect(server.requests.first?.query?.contains("q=from:landlord") == true || server.requests.first?.query?.contains("q=from%3Alandlord") == true)
    }

    @Test func httpClientReadsMessageAndDecodesMultipartBase64URLBody() async throws {
        let server = MockGmailServer()
        let plainBody = "Hello,\nRent goes up to 1,500 EUR on 1 June."
        let encodedBody = Data(plainBody.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        server.route("/gmail/v1/users/me/messages/msg-2") { _ in
            (
                200,
                [
                    "id": "msg-2",
                    "threadId": "thr-2",
                    "snippet": "Hello, Rent goes up...",
                    "payload": [
                        "mimeType": "multipart/alternative",
                        "headers": [
                            ["name": "From", "value": "Landlord <landlord@example.com>"],
                            ["name": "To", "value": "Me <me@example.com>"],
                            ["name": "Subject", "value": "June rent"],
                            ["name": "Date", "value": "Tue, 13 May 2026 10:00:00 +0200"],
                        ],
                        "parts": [
                            [
                                "mimeType": "text/plain",
                                "body": ["data": encodedBody],
                            ],
                            [
                                "mimeType": "text/html",
                                "body": ["data": "PGI+SFRNTDwvYj4"],
                            ],
                        ],
                    ],
                ])
        }

        let oauth = try await Self.makeOAuthClient()
        let client = HTTPGmailClient(oauth: oauth, session: server.session)
        let message = try await client.readMessage(id: "msg-2")

        #expect(message.id == "msg-2")
        #expect(message.threadID == "thr-2")
        #expect(message.sender == "Landlord <landlord@example.com>")
        #expect(message.recipients == ["Me <me@example.com>"])
        #expect(message.subject == "June rent")
        #expect(message.date == "Tue, 13 May 2026 10:00:00 +0200")
        #expect(message.body == plainBody)
    }

    @Test func httpClientReadsThreadInOrder() async throws {
        let server = MockGmailServer()
        func encode(_ text: String) -> String {
            Data(text.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let body1 = encode("Friday at 8?")
        let body2 = encode("Sounds great!")
        server.route("/gmail/v1/users/me/threads/thr-9") { _ in
            (
                200,
                [
                    "id": "thr-9",
                    "messages": [
                        [
                            "id": "m1",
                            "threadId": "thr-9",
                            "snippet": "First",
                            "payload": [
                                "mimeType": "text/plain",
                                "headers": [
                                    ["name": "From", "value": "Alice <alice@example.com>"],
                                    ["name": "Subject", "value": "Dinner"],
                                    ["name": "Date", "value": "Wed, 14 May 2026 12:00:00 +0200"],
                                ],
                                "body": ["data": body1],
                            ],
                        ],
                        [
                            "id": "m2",
                            "threadId": "thr-9",
                            "snippet": "Second",
                            "payload": [
                                "mimeType": "text/plain",
                                "headers": [
                                    ["name": "From", "value": "Bob <bob@example.com>"],
                                    ["name": "Subject", "value": "Re: Dinner"],
                                    ["name": "Date", "value": "Wed, 14 May 2026 12:30:00 +0200"],
                                ],
                                "body": ["data": body2],
                            ],
                        ],
                    ],
                ])
        }

        let oauth = try await Self.makeOAuthClient()
        let client = HTTPGmailClient(oauth: oauth, session: server.session)
        let thread = try await client.readThread(id: "thr-9")

        #expect(thread.id == "thr-9")
        #expect(thread.messages.map(\.id) == ["m1", "m2"])
        #expect(thread.messages.map(\.body) == ["Friday at 8?", "Sounds great!"])
        #expect(thread.messages.map(\.sender) == ["Alice <alice@example.com>", "Bob <bob@example.com>"])
    }

    @Test func httpClientExtractsAttachmentMetadataWithoutFetchingBytes() async throws {
        let server = MockGmailServer()
        let encodedBody = Data("Please see attached.".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        server.route("/gmail/v1/users/me/messages/msg-att") { _ in
            (
                200,
                [
                    "id": "msg-att",
                    "threadId": "thr-att",
                    "snippet": "Please see attached.",
                    "payload": [
                        "mimeType": "multipart/mixed",
                        "headers": [
                            ["name": "From", "value": "Accounts <accounts@example.com>"],
                            ["name": "Subject", "value": "Invoice"],
                            ["name": "Date", "value": "Thu, 15 May 2026 08:00:00 +0200"],
                        ],
                        "parts": [
                            [
                                "mimeType": "text/plain",
                                "body": ["data": encodedBody],
                            ],
                            [
                                "filename": "invoice-may.pdf",
                                "mimeType": "application/pdf",
                                "body": [
                                    "attachmentId": "ANGjdJ8-att-123",
                                    "size": 48_120,
                                ],
                            ],
                        ],
                    ],
                ])
        }

        let oauth = try await Self.makeOAuthClient()
        let client = HTTPGmailClient(oauth: oauth, session: server.session)
        let message = try await client.readMessage(id: "msg-att")

        #expect(message.body == "Please see attached.")
        #expect(message.attachments == [
            GmailAttachment(
                name: "invoice-may.pdf",
                mimeType: "application/pdf",
                sizeBytes: 48_120,
                attachmentID: "ANGjdJ8-att-123"
            )
        ])
        // Only the message endpoint was hit; attachment bytes were never fetched.
        #expect(server.requests.count == 1)
    }
}

/// Minimal URLProtocol mock for Gmail REST API tests.
final class MockGmailServer: Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let query: String?
        let authorization: String?
    }

    let id = UUID().uuidString
    private let state = Mutex<State>(State())

    private struct State {
        var routes: [String: @Sendable (RecordedRequest) -> (Int, [String: Any])] = [:]
        var requests: [RecordedRequest] = []
    }

    func route(_ path: String, handler: @escaping @Sendable (RecordedRequest) -> (Int, [String: Any])) {
        state.withLock { $0.routes[path] = handler }
    }

    var requests: [RecordedRequest] { state.withLock { $0.requests } }

    var session: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockGmailProtocol.self]
        MockGmailProtocol.register(self)
        cfg.httpAdditionalHeaders = [MockGmailProtocol.header: id]
        return URLSession(configuration: cfg)
    }

    fileprivate func handle(_ recorded: RecordedRequest) -> (Int, Data) {
        let handler = state.withLock { s -> (@Sendable (RecordedRequest) -> (Int, [String: Any]))? in
            s.requests.append(recorded)
            return s.routes[recorded.path]
        }
        guard let handler else { return (404, Data(#"{"error":{"message":"not found"}}"#.utf8)) }
        let (status, json) = handler(recorded)
        let data = try! JSONSerialization.data(withJSONObject: json)
        return (status, data)
    }
}

final class MockGmailProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Zwei-Mock-Gmail"
    private static let servers = Mutex<[String: WeakBox]>([:])

    private struct WeakBox: @unchecked Sendable { weak var server: MockGmailServer? }

    static func register(_ server: MockGmailServer) {
        servers.withLock { $0[server.id] = WeakBox(server: server) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        let server = Self.servers.withLock { $0[id]?.server }
        let recorded = MockGmailServer.RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            query: request.url?.query,
            authorization: request.value(forHTTPHeaderField: "Authorization"))
        let (status, data) = server?.handle(recorded) ?? (500, Data())
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
