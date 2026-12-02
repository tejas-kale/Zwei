import Foundation
import ZweiDomain

/// A single post read from X.
public struct XPost: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let text: String
    public let authorUsername: String
    public let authorName: String?
    public let createdAt: String?

    public init(
        id: String,
        text: String,
        authorUsername: String,
        authorName: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.text = text
        self.authorUsername = authorUsername
        self.authorName = authorName
        self.createdAt = createdAt
    }

    /// Canonical link to the post on X (`https://x.com/<username>/status/<id>`).
    public var canonicalURL: URL {
        let handle = authorUsername.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        if handle.isEmpty {
            return URL(string: "https://x.com/i/status/\(id)")!
        }
        return URL(string: "https://x.com/\(handle)/status/\(id)")!
    }
}

/// One of the user's X lists.
public struct XList: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

public enum XClientError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case userNotFound(String)
    case listNotFound(String)
    case httpError(statusCode: Int, detail: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "X is not connected."
        case .userNotFound(let handle):
            "No X user found with handle '@\(handle)'."
        case .listNotFound(let list):
            "No X list found matching '\(list)'."
        case .httpError(let statusCode, let detail):
            detail.isEmpty ? "X API HTTP \(statusCode)" : "X API HTTP \(statusCode): \(detail)"
        case .invalidResponse:
            "Invalid response from X API."
        }
    }
}

/// Strictly read-only client for X API v2. Exposes no posting, replying, liking, or other write operations.
public protocol XClient: Sendable {
    func searchRecentPosts(query: String, maxResults: Int) async throws -> [XPost]
    func userPosts(username: String, maxResults: Int) async throws -> [XPost]
    func bookmarks(maxResults: Int) async throws -> [XPost]
    func lists() async throws -> [XList]
    func listPosts(listID: String, maxResults: Int) async throws -> [XPost]
}

/// Live X API v2 read-only client backed by `XOAuth` and `XHTTPTransport`.
public struct LiveXClient: XClient, Sendable {
    public static let baseURL = URL(string: "https://api.x.com/2")!

    private let oauthProvider: @Sendable () -> XOAuth?
    private let transport: XHTTPTransport

    public init(oauth: XOAuth, transport: @escaping XHTTPTransport = defaultXHTTPTransport) {
        self.oauthProvider = { oauth }
        self.transport = transport
    }

    public init(
        oauthProvider: @escaping @Sendable () -> XOAuth?,
        transport: @escaping XHTTPTransport = defaultXHTTPTransport
    ) {
        self.oauthProvider = oauthProvider
        self.transport = transport
    }

    public func searchRecentPosts(query: String, maxResults: Int) async throws -> [XPost] {
        guard maxResults > 0 else { return [] }
        let wireMax = min(max(maxResults, 10), 100)
        let response: TweetsResponse = try await get(
            path: "tweets/search/recent",
            queryItems: [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "max_results", value: String(wireMax)),
                URLQueryItem(name: "tweet.fields", value: "created_at,author_id"),
                URLQueryItem(name: "expansions", value: "author_id"),
                URLQueryItem(name: "user.fields", value: "username,name"),
            ]
        )
        return Array(response.posts.prefix(maxResults))
    }

    public func userPosts(username: String, maxResults: Int) async throws -> [XPost] {
        guard maxResults > 0 else { return [] }
        let cleaned = username
            .trimmingCharacters(in: CharacterSet(charactersIn: "@ \n\t"))
            .filter { !$0.isWhitespace }
        guard !cleaned.isEmpty else { throw XClientError.userNotFound(username) }
        let encodedHandle = cleaned.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleaned
        let user: SingleUserResponse = try await get(
            path: "users/by/username/\(encodedHandle)",
            queryItems: [URLQueryItem(name: "user.fields", value: "username,name")]
        )
        guard let author = user.data else { throw XClientError.userNotFound(cleaned) }
        let wireMax = min(max(maxResults, 5), 100)
        let response: TweetsResponse = try await get(
            path: "users/\(author.id)/tweets",
            queryItems: [
                URLQueryItem(name: "max_results", value: String(wireMax)),
                URLQueryItem(name: "tweet.fields", value: "created_at,author_id"),
                URLQueryItem(name: "expansions", value: "author_id"),
                URLQueryItem(name: "user.fields", value: "username,name"),
            ]
        )
        return Array(response.posts(defaultAuthor: author).prefix(maxResults))
    }

    public func bookmarks(maxResults: Int) async throws -> [XPost] {
        guard maxResults > 0 else { return [] }
        let me = try await authenticatedUser()
        let wireMax = min(max(maxResults, 1), 100)
        let response: TweetsResponse = try await get(
            path: "users/\(me.id)/bookmarks",
            queryItems: [
                URLQueryItem(name: "max_results", value: String(wireMax)),
                URLQueryItem(name: "tweet.fields", value: "created_at,author_id"),
                URLQueryItem(name: "expansions", value: "author_id"),
                URLQueryItem(name: "user.fields", value: "username,name"),
            ]
        )
        return Array(response.posts.prefix(maxResults))
    }

    public func lists() async throws -> [XList] {
        let me = try await authenticatedUser()
        let response: ListsResponse = try await get(
            path: "users/\(me.id)/owned_lists",
            queryItems: [URLQueryItem(name: "list.fields", value: "description")]
        )
        return (response.data ?? []).map { XList(id: $0.id, name: $0.name, description: $0.description) }
    }

    public func listPosts(listID: String, maxResults: Int) async throws -> [XPost] {
        guard maxResults > 0 else { return [] }
        let wireMax = min(max(maxResults, 1), 100)
        let response: TweetsResponse = try await get(
            path: "lists/\(listID)/tweets",
            queryItems: [
                URLQueryItem(name: "max_results", value: String(wireMax)),
                URLQueryItem(name: "tweet.fields", value: "created_at,author_id"),
                URLQueryItem(name: "expansions", value: "author_id"),
                URLQueryItem(name: "user.fields", value: "username,name"),
            ]
        )
        return Array(response.posts.prefix(maxResults))
    }

    private func authenticatedUser() async throws -> APIUser {
        let me: SingleUserResponse = try await get(
            path: "users/me",
            queryItems: [URLQueryItem(name: "user.fields", value: "username,name")]
        )
        guard let user = me.data else { throw XClientError.invalidResponse }
        return user
    }

    private func get<T: Decodable>(path: String, queryItems: [URLQueryItem]) async throws -> T {
        guard let oauth = oauthProvider() else { throw XClientError.notConnected }
        let token: String
        do {
            token = try await oauth.validAccessToken()
        } catch XOAuthError.notConnected {
            throw XClientError.notConnected
        }
        var components = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await transport(request)
        guard (200 ..< 300).contains(response.statusCode) else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw XClientError.httpError(statusCode: response.statusCode, detail: detail)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Wire payloads

    private struct SingleUserResponse: Decodable {
        let data: APIUser?
    }

    private struct APIUser: Decodable {
        let id: String
        let username: String
        let name: String?
    }

    private struct TweetsResponse: Decodable {
        struct Tweet: Decodable {
            let id: String
            let text: String
            let authorID: String?
            let createdAt: String?

            private enum CodingKeys: String, CodingKey {
                case id, text
                case authorID = "author_id"
                case createdAt = "created_at"
            }
        }

        struct Includes: Decodable {
            let users: [APIUser]?
        }

        let data: [Tweet]?
        let includes: Includes?

        var posts: [XPost] { posts(defaultAuthor: nil) }

        func posts(defaultAuthor: APIUser?) -> [XPost] {
            let usersByID = Dictionary(
                uniqueKeysWithValues: (includes?.users ?? []).map { ($0.id, $0) })
            return (data ?? []).map { tweet in
                let author = tweet.authorID.flatMap { usersByID[$0] } ?? defaultAuthor
                return XPost(
                    id: tweet.id,
                    text: tweet.text,
                    authorUsername: author?.username ?? "",
                    authorName: author?.name,
                    createdAt: tweet.createdAt
                )
            }
        }
    }

    private struct ListsResponse: Decodable {
        struct Item: Decodable {
            let id: String
            let name: String
            let description: String?
        }

        let data: [Item]?
    }
}
