import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct XClientTests {
    private static func connectedOAuth(
        token: String = "x-bearer-token",
        transport: @escaping XHTTPTransport = defaultXHTTPTransport
    ) -> XOAuth {
        let store = InMemoryXTokenStore(
            initial: XTokens(
                accessToken: token,
                refreshToken: "x-refresh",
                expiresAt: Date().addingTimeInterval(3600),
                scope: XOAuth.readOnlyScopes.joined(separator: " ")
            ))
        return XOAuth(
            configuration: XOAuthConfiguration(clientID: "cid", redirectURI: URL(string: "zwei://oauth/x")!),
            tokenStore: store,
            transport: transport
        )
    }

    private static func jsonResponse(_ json: String, for request: URLRequest, status: Int = 200) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (Data(json.utf8), response)
    }

    @Test func searchRecentPostsDecodesCanonicalURLsAndRespectsMaxResults() async throws {
        let recorded = Mutex<[URLRequest]>([])
        let client = LiveXClient(oauth: Self.connectedOAuth()) { request in
            recorded.withLock { $0.append(request) }
            let json = """
                {
                  "data": [
                    { "id": "101", "text": "Swift 6 is great", "author_id": "u1", "created_at": "2026-11-29T10:00:00Z" },
                    { "id": "102", "text": "Second post", "author_id": "u2", "created_at": "2026-11-29T10:05:00Z" },
                    { "id": "103", "text": "Third post", "author_id": "u1", "created_at": "2026-11-29T10:10:00Z" }
                  ],
                  "includes": {
                    "users": [
                      { "id": "u1", "username": "alice", "name": "Alice" },
                      { "id": "u2", "username": "bob", "name": "Bob" }
                    ]
                  }
                }
                """
            return Self.jsonResponse(json, for: request)
        }

        let posts = try await client.searchRecentPosts(query: "Swift 6", maxResults: 2)

        #expect(posts.count == 2)
        #expect(posts[0].id == "101")
        #expect(posts[0].authorUsername == "alice")
        #expect(posts[0].canonicalURL == URL(string: "https://x.com/alice/status/101")!)
        #expect(posts[1].canonicalURL == URL(string: "https://x.com/bob/status/102")!)

        let req = try #require(recorded.withLock { $0.first })
        #expect(req.httpMethod == "GET")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer x-bearer-token")
        #expect(req.url?.path == "/2/tweets/search/recent")
    }

    @Test func userPostsResolvesUsernameAndStripsLeadingAt() async throws {
        let recorded = Mutex<[URLRequest]>([])
        let client = LiveXClient(oauth: Self.connectedOAuth()) { request in
            recorded.withLock { $0.append(request) }
            switch request.url?.path {
            case "/2/users/by/username/tejas":
                return Self.jsonResponse(#"{"data":{"id":"42","username":"tejas","name":"Tejas"}}"#, for: request)
            case "/2/users/42/tweets":
                return Self.jsonResponse(
                    """
                    {
                      "data": [{ "id": "201", "text": "Building Zwei", "author_id": "42" }],
                      "includes": { "users": [{ "id": "42", "username": "tejas", "name": "Tejas" }] }
                    }
                    """,
                    for: request)
            default:
                return Self.jsonResponse("{}", for: request, status: 404)
            }
        }

        let posts = try await client.userPosts(username: "@tejas", maxResults: 5)

        #expect(posts.count == 1)
        #expect(posts[0].text == "Building Zwei")
        #expect(posts[0].canonicalURL == URL(string: "https://x.com/tejas/status/201")!)
        #expect(recorded.withLock { $0.allSatisfy { $0.httpMethod == "GET" } })
    }

    @Test func bookmarksAndListPostsUseAuthenticatedUserReadEndpointsOnly() async throws {
        let recorded = Mutex<[URLRequest]>([])
        let client = LiveXClient(oauth: Self.connectedOAuth()) { request in
            recorded.withLock { $0.append(request) }
            switch request.url?.path {
            case "/2/users/me":
                return Self.jsonResponse(#"{"data":{"id":"me-1","username":"owner","name":"Owner"}}"#, for: request)
            case "/2/users/me-1/bookmarks":
                return Self.jsonResponse(
                    """
                    {
                      "data": [{ "id": "301", "text": "Saved thread", "author_id": "u9" }],
                      "includes": { "users": [{ "id": "u9", "username": "writer", "name": "Writer" }] }
                    }
                    """,
                    for: request)
            case "/2/users/me-1/owned_lists":
                return Self.jsonResponse(
                    #"{"data":[{"id":"list-7","name":"AI Research","description":"Papers"}]}"#,
                    for: request)
            case "/2/lists/list-7/tweets":
                return Self.jsonResponse(
                    """
                    {
                      "data": [{ "id": "401", "text": "New paper out", "author_id": "u8" }],
                      "includes": { "users": [{ "id": "u8", "username": "lab", "name": "Lab" }] }
                    }
                    """,
                    for: request)
            default:
                return Self.jsonResponse("{}", for: request, status: 404)
            }
        }

        let bookmarks = try await client.bookmarks(maxResults: 5)
        let lists = try await client.lists()
        let listPosts = try await client.listPosts(listID: "list-7", maxResults: 5)

        #expect(bookmarks.map(\.canonicalURL) == [URL(string: "https://x.com/writer/status/301")!])
        #expect(lists == [XList(id: "list-7", name: "AI Research", description: "Papers")])
        #expect(listPosts.map(\.canonicalURL) == [URL(string: "https://x.com/lab/status/401")!])
        #expect(recorded.withLock { $0.allSatisfy { $0.httpMethod == "GET" } })
    }
}
