import Foundation
import ZweiDomain
import Security
import Synchronization

/// HTTP transport seam for GitHub REST API calls. Defaults to `URLSession.shared` in production.
public typealias GitHubHTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public func defaultGitHubHTTPTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
        throw GitHubClientError.invalidResponse
    }
    return (data, http)
}

/// Port for persisting the user's GitHub Personal Access Token. In production, backed by iCloud-synced Keychain only.
public protocol GitHubTokenStore: Sendable {
    func load() async throws -> String?
    func save(_ token: String) async throws
    func delete() async throws
}

/// Ephemeral in-memory token store for tests.
public final class InMemoryGitHubTokenStore: GitHubTokenStore, Sendable {
    private let token = Mutex<String?>(nil)

    public init(initial: String? = nil) {
        token.withLock { $0 = initial }
    }

    public func load() async throws -> String? {
        token.withLock { $0 }
    }

    public func save(_ token: String) async throws {
        self.token.withLock { $0 = token }
    }

    public func delete() async throws {
        token.withLock { $0 = nil }
    }
}

/// Keychain-backed GitHub token store synced through iCloud Keychain.
///
/// Tokens are kept only in the data-protection Keychain (`kSecAttrSynchronizable = true`,
/// `kSecAttrAccessibleAfterFirstUnlock`) and never written to chats, UserDefaults, or logs.
public struct KeychainGitHubTokenStore: GitHubTokenStore, Sendable {
    public static let defaultService = "com.tejaskale.zwei.github"
    public static let defaultAccount = "personal-access-token"

    public let service: String
    public let account: String

    public init(service: String = Self.defaultService, account: String = Self.defaultAccount) {
        self.service = service
        self.account = account
    }

    public func load() async throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw GitHubClientError.keychainError(status)
        }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    public func save(_ token: String) async throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try await delete()
            return
        }
        let data = Data(trimmed.utf8)
        let query = baseQuery()
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw GitHubClientError.keychainError(updateStatus)
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw GitHubClientError.keychainError(addStatus)
        }
    }

    public func delete() async throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GitHubClientError.keychainError(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
        ]
    }
}

/// Summary of one GitHub repository.
public struct GitHubRepository: Codable, Sendable, Hashable, Identifiable {
    public let id: Int
    public let fullName: String
    public let description: String?
    public let isPrivate: Bool
    public let language: String?
    public let openIssuesCount: Int
    public let updatedAt: String?
    public let htmlURL: URL

    public init(
        id: Int,
        fullName: String,
        description: String? = nil,
        isPrivate: Bool = false,
        language: String? = nil,
        openIssuesCount: Int = 0,
        updatedAt: String? = nil,
        htmlURL: URL
    ) {
        self.id = id
        self.fullName = fullName
        self.description = description
        self.isPrivate = isPrivate
        self.language = language
        self.openIssuesCount = openIssuesCount
        self.updatedAt = updatedAt
        self.htmlURL = htmlURL
    }
}

/// One comment on a GitHub issue or pull request.
public struct GitHubComment: Codable, Sendable, Hashable {
    public let author: String
    public let body: String
    public let createdAt: String?

    public init(author: String, body: String, createdAt: String? = nil) {
        self.author = author
        self.body = body
        self.createdAt = createdAt
    }
}

/// A GitHub issue or pull request.
public struct GitHubIssue: Codable, Sendable, Hashable {
    public let number: Int
    public let title: String
    public let state: String
    public let isPullRequest: Bool
    public let author: String
    public let repository: String?
    public let labels: [String]
    public let body: String?
    public let updatedAt: String?
    public let htmlURL: URL
    public let comments: [GitHubComment]

    public init(
        number: Int,
        title: String,
        state: String,
        isPullRequest: Bool = false,
        author: String,
        repository: String? = nil,
        labels: [String] = [],
        body: String? = nil,
        updatedAt: String? = nil,
        htmlURL: URL,
        comments: [GitHubComment] = []
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.isPullRequest = isPullRequest
        self.author = author
        self.repository = repository
        self.labels = labels
        self.body = body
        self.updatedAt = updatedAt
        self.htmlURL = htmlURL
        self.comments = comments
    }
}

/// One GitHub notification item.
public struct GitHubNotification: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let repository: String
    public let reason: String
    public let subjectType: String
    public let subjectTitle: String
    public let unread: Bool
    public let updatedAt: String?
    public let htmlURL: URL?

    public init(
        id: String,
        repository: String,
        reason: String,
        subjectType: String,
        subjectTitle: String,
        unread: Bool,
        updatedAt: String? = nil,
        htmlURL: URL? = nil
    ) {
        self.id = id
        self.repository = repository
        self.reason = reason
        self.subjectType = subjectType
        self.subjectTitle = subjectTitle
        self.unread = unread
        self.updatedAt = updatedAt
        self.htmlURL = htmlURL
    }
}

/// One commit found by GitHub's commit search (default branches only).
public struct GitHubCommit: Codable, Sendable, Hashable {
    public let sha: String
    public let message: String
    public let repository: String
    public let author: String
    public let date: String?
    public let htmlURL: URL

    public init(sha: String, message: String, repository: String, author: String, date: String? = nil, htmlURL: URL) {
        self.sha = sha
        self.message = message
        self.repository = repository
        self.author = author
        self.date = date
        self.htmlURL = htmlURL
    }
}

public struct GitHubNotificationsPage: Sendable {
    public var notifications: [GitHubNotification]
    public var lastModified: String
}

public enum GitHubClientError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case invalidRepository(String)
    case httpError(statusCode: Int, detail: String)
    case invalidResponse
    case keychainError(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "GitHub is not connected."
        case .invalidRepository(let repo):
            "Invalid GitHub repository '\(repo)'. Expected 'owner/name'."
        case .httpError(let statusCode, let detail):
            detail.isEmpty ? "GitHub API HTTP \(statusCode)" : "GitHub API HTTP \(statusCode): \(detail)"
        case .invalidResponse:
            "Invalid response from GitHub API."
        case .keychainError(let status):
            "GitHub Keychain error (\(status))."
        }
    }
}

/// Strictly read-only client for the GitHub REST API v3. Exposes no write operations.
public protocol GitHubClient: Sendable {
    func listRepositories(limit: Int) async throws -> [GitHubRepository]
    func searchIssues(query: String, limit: Int) async throws -> [GitHubIssue]
    func searchCommits(query: String, limit: Int) async throws -> [GitHubCommit]
    func getIssue(owner: String, repo: String, number: Int) async throws -> GitHubIssue
    func listNotifications(includeRead: Bool, limit: Int) async throws -> [GitHubNotification]
    func pollNotifications(lastModified: String?, includeRead: Bool) async throws -> GitHubNotificationsPage
    func listNotifications(includeRead: Bool, participating: Bool, limit: Int) async throws -> [GitHubNotification]
    func pollNotifications(lastModified: String?, includeRead: Bool, participating: Bool) async throws -> GitHubNotificationsPage
}

public extension GitHubClient {
    func searchCommits(query: String, limit: Int) async throws -> [GitHubCommit] {
        throw GitHubClientError.invalidResponse
    }

    func listNotifications(includeRead: Bool, participating: Bool, limit: Int) async throws -> [GitHubNotification] {
        guard !participating else { throw GitHubClientError.invalidResponse }
        return try await listNotifications(includeRead: includeRead, limit: limit)
    }

    func pollNotifications(lastModified: String?, includeRead: Bool, participating: Bool) async throws -> GitHubNotificationsPage {
        guard !participating else { throw GitHubClientError.invalidResponse }
        return try await pollNotifications(lastModified: lastModified, includeRead: includeRead)
    }

    func pollNotifications(lastModified: String?, includeRead: Bool) async throws -> GitHubNotificationsPage {
        throw GitHubClientError.invalidResponse
    }
}

/// Live read-only GitHub REST API v3 client backed by `GitHubTokenStore` and `GitHubHTTPTransport`.
public struct LiveGitHubClient: GitHubClient, Sendable {
    public static let baseURL = URL(string: "https://api.github.com")!

    let tokenStore: any GitHubTokenStore
    let transport: GitHubHTTPTransport

    public init(
        tokenStore: any GitHubTokenStore = KeychainGitHubTokenStore(),
        transport: @escaping GitHubHTTPTransport = defaultGitHubHTTPTransport
    ) {
        self.tokenStore = tokenStore
        self.transport = transport
    }

    public func listRepositories(limit: Int) async throws -> [GitHubRepository] {
        let count = min(max(limit, 1), 50)
        let repos: [APIRepository] = try await get(
            path: "user/repos",
            queryItems: [
                URLQueryItem(name: "sort", value: "updated"),
                URLQueryItem(name: "direction", value: "desc"),
                URLQueryItem(name: "per_page", value: String(count)),
            ]
        )
        return repos.map {
            GitHubRepository(
                id: $0.id,
                fullName: $0.fullName,
                description: $0.description,
                isPrivate: $0.isPrivate,
                language: $0.language,
                openIssuesCount: $0.openIssuesCount,
                updatedAt: $0.updatedAt,
                htmlURL: $0.htmlURL
            )
        }
    }

    public func searchIssues(query: String, limit: Int) async throws -> [GitHubIssue] {
        let count = min(max(limit, 1), 30)
        let response: APISearchIssuesResponse = try await get(
            path: "search/issues",
            queryItems: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "per_page", value: String(count)),
            ]
        )
        return response.items.map { item in
            GitHubIssue(
                number: item.number,
                title: item.title,
                state: item.state,
                isPullRequest: item.pullRequest != nil,
                author: item.user?.login ?? "unknown",
                repository: Self.repositoryName(from: item.repositoryURL),
                labels: (item.labels ?? []).map(\.name),
                body: item.body,
                updatedAt: item.updatedAt,
                htmlURL: item.htmlURL
            )
        }
    }

    public func searchCommits(query: String, limit: Int) async throws -> [GitHubCommit] {
        let count = min(max(limit, 1), 50)
        // Commit search does not resolve `@me` the way issue search does: put the token's login in its place.
        var resolved = query
        if resolved.contains("@me") {
            let user: APIUser = try await get(path: "user", queryItems: [])
            resolved = resolved.replacingOccurrences(of: "@me", with: user.login)
        }
        let response: APISearchCommitsResponse = try await get(
            path: "search/commits",
            queryItems: [
                URLQueryItem(name: "q", value: resolved),
                URLQueryItem(name: "sort", value: "committer-date"),
                URLQueryItem(name: "order", value: "desc"),
                URLQueryItem(name: "per_page", value: String(count)),
            ]
        )
        return response.items.map { item in
            GitHubCommit(
                sha: item.sha,
                message: item.commit.message,
                repository: item.repository.fullName,
                author: item.author?.login ?? item.commit.author?.name ?? "unknown",
                date: item.commit.committer?.date ?? item.commit.author?.date,
                htmlURL: item.htmlURL
            )
        }
    }

    public func getIssue(owner: String, repo: String, number: Int) async throws -> GitHubIssue {
        let safeOwner = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let safeRepo = repo.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repo
        let item: APIIssue = try await get(
            path: "repos/\(safeOwner)/\(safeRepo)/issues/\(number)",
            queryItems: []
        )
        let apiComments: [APIComment] =
            (try? await get(
                path: "repos/\(safeOwner)/\(safeRepo)/issues/\(number)/comments",
                queryItems: [URLQueryItem(name: "per_page", value: "20")]
            )) ?? []
        let comments = apiComments.map {
            GitHubComment(author: $0.user?.login ?? "unknown", body: $0.body, createdAt: $0.createdAt)
        }
        return GitHubIssue(
            number: item.number,
            title: item.title,
            state: item.state,
            isPullRequest: item.pullRequest != nil,
            author: item.user?.login ?? "unknown",
            repository: "\(owner)/\(repo)",
            labels: (item.labels ?? []).map(\.name),
            body: item.body,
            updatedAt: item.updatedAt,
            htmlURL: item.htmlURL,
            comments: comments
        )
    }

    public func listNotifications(includeRead: Bool, limit: Int) async throws -> [GitHubNotification] {
        try await listNotifications(includeRead: includeRead, participating: false, limit: limit)
    }

    public func listNotifications(includeRead: Bool, participating: Bool, limit: Int) async throws -> [GitHubNotification] {
        let count = min(max(limit, 1), 30)
        let items: [APINotification] = try await get(
            path: "notifications",
            queryItems: [
                URLQueryItem(name: "all", value: includeRead ? "true" : "false"),
                URLQueryItem(name: "participating", value: participating ? "true" : "false"),
                URLQueryItem(name: "per_page", value: String(count)),
            ]
        )
        return items.map { item in
            GitHubNotification(
                id: item.id,
                repository: item.repository.fullName,
                reason: item.reason,
                subjectType: item.subject.type,
                subjectTitle: item.subject.title,
                unread: item.unread,
                updatedAt: item.updatedAt,
                htmlURL: Self.notificationWebURL(apiURL: item.subject.url, fallbackRepo: item.repository.htmlURL)
            )
        }
    }

    /// Reads notifications conditionally, keeping the previous cursor when GitHub returns 304.
    public func pollNotifications(lastModified: String?, includeRead: Bool) async throws -> GitHubNotificationsPage {
        try await pollNotifications(lastModified: lastModified, includeRead: includeRead, participating: false)
    }

    public func pollNotifications(lastModified: String?, includeRead: Bool, participating: Bool) async throws -> GitHubNotificationsPage {
        guard let token = try await tokenStore.load(), !token.isEmpty else { throw GitHubClientError.notConnected }
        var components = URLComponents(url: Self.baseURL.appendingPathComponent("notifications"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "all", value: includeRead ? "true" : "false"), URLQueryItem(name: "participating", value: participating ? "true" : "false"), URLQueryItem(name: "per_page", value: "100")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Zwei", forHTTPHeaderField: "User-Agent")
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        var items: [APINotification] = []
        var cursor: String?
        var visited = Set<URL>()
        while true {
            guard let url = request.url, visited.insert(url).inserted, url.scheme == "https", url.host == Self.baseURL.host else {
                throw GitHubClientError.invalidResponse
            }
            let (data, response) = try await transport(request)
            if response.statusCode == 304, items.isEmpty, let lastModified {
                return GitHubNotificationsPage(notifications: [], lastModified: lastModified)
            }
            guard (200..<300).contains(response.statusCode) else {
                throw GitHubClientError.httpError(statusCode: response.statusCode, detail: Self.extractErrorDetail(from: data))
            }
            if cursor == nil { cursor = response.value(forHTTPHeaderField: "Last-Modified") }
            items += try JSONDecoder().decode([APINotification].self, from: data)
            guard let link = response.value(forHTTPHeaderField: "Link"),
                let part = link.split(separator: ",").first(where: { $0.contains("rel=\"next\"") }),
                let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end,
                let next = URL(string: String(part[part.index(after: start)..<end]))
            else { break }
            request.url = next
            request.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
        }
        guard let cursor, !cursor.isEmpty else { throw GitHubClientError.invalidResponse }
        return GitHubNotificationsPage(notifications: items.map {
            GitHubNotification(id: $0.id, repository: $0.repository.fullName, reason: $0.reason,
                subjectType: $0.subject.type, subjectTitle: $0.subject.title, unread: $0.unread,
                updatedAt: $0.updatedAt, htmlURL: Self.notificationWebURL(apiURL: $0.subject.url, fallbackRepo: $0.repository.htmlURL))
        }, lastModified: cursor)
    }

    private func get<T: Decodable>(path: String, queryItems: [URLQueryItem]) async throws -> T {
        guard let token = try await tokenStore.load(), !token.isEmpty else {
            throw GitHubClientError.notConnected
        }
        var components = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Zwei", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await transport(request)
        guard (200 ..< 300).contains(response.statusCode) else {
            let detail = Self.extractErrorDetail(from: data)
            throw GitHubClientError.httpError(statusCode: response.statusCode, detail: detail)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func extractErrorDetail(from data: Data) -> String {
        if let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: data), let message = parsed.message {
            return message
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func repositoryName(from repositoryURL: String?) -> String? {
        guard let repositoryURL, let range = repositoryURL.range(of: "/repos/") else { return nil }
        return String(repositoryURL[range.upperBound...])
    }

    private static func notificationWebURL(apiURL: String?, fallbackRepo: URL?) -> URL? {
        guard let apiURL else { return fallbackRepo }
        let web = apiURL
            .replacingOccurrences(of: "https://api.github.com/repos/", with: "https://github.com/")
            .replacingOccurrences(of: "/pulls/", with: "/pull/")
        return URL(string: web) ?? fallbackRepo
    }

    // MARK: Wire payloads

    private struct APIErrorBody: Decodable {
        let message: String?
    }

    private struct APIUser: Decodable {
        let login: String
    }

    private struct APISearchCommitsResponse: Decodable {
        struct Item: Decodable {
            struct Commit: Decodable {
                struct Person: Decodable {
                    let name: String?
                    let date: String?
                }
                let message: String
                let author: Person?
                let committer: Person?
            }
            struct Repository: Decodable {
                let fullName: String
                private enum CodingKeys: String, CodingKey { case fullName = "full_name" }
            }
            let sha: String
            let htmlURL: URL
            let commit: Commit
            let author: APIUser?
            let repository: Repository
            private enum CodingKeys: String, CodingKey {
                case sha, commit, author, repository
                case htmlURL = "html_url"
            }
        }
        let items: [Item]
    }

    private struct APILabel: Decodable {
        let name: String
    }

    private struct APIPullRequestMarker: Decodable {}

    private struct APIRepository: Decodable {
        let id: Int
        let fullName: String
        let description: String?
        let isPrivate: Bool
        let language: String?
        let openIssuesCount: Int
        let updatedAt: String?
        let htmlURL: URL

        private enum CodingKeys: String, CodingKey {
            case id, description, language
            case fullName = "full_name"
            case isPrivate = "private"
            case openIssuesCount = "open_issues_count"
            case updatedAt = "updated_at"
            case htmlURL = "html_url"
        }
    }

    private struct APIIssue: Decodable {
        let number: Int
        let title: String
        let state: String
        let user: APIUser?
        let labels: [APILabel]?
        let body: String?
        let updatedAt: String?
        let htmlURL: URL
        let repositoryURL: String?
        let pullRequest: APIPullRequestMarker?

        private enum CodingKeys: String, CodingKey {
            case number, title, state, user, labels, body
            case updatedAt = "updated_at"
            case htmlURL = "html_url"
            case repositoryURL = "repository_url"
            case pullRequest = "pull_request"
        }
    }

    private struct APISearchIssuesResponse: Decodable {
        let items: [APIIssue]
    }

    private struct APIComment: Decodable {
        let user: APIUser?
        let body: String
        let createdAt: String?

        private enum CodingKeys: String, CodingKey {
            case user, body
            case createdAt = "created_at"
        }
    }

    private struct APINotification: Decodable {
        struct Subject: Decodable {
            let title: String
            let type: String
            let url: String?
        }

        struct Repo: Decodable {
            let fullName: String
            let htmlURL: URL?

            private enum CodingKeys: String, CodingKey {
                case fullName = "full_name"
                case htmlURL = "html_url"
            }
        }

        let id: String
        let reason: String
        let unread: Bool
        let updatedAt: String?
        let subject: Subject
        let repository: Repo

        private enum CodingKeys: String, CodingKey {
            case id, reason, unread, subject, repository
            case updatedAt = "updated_at"
        }
    }
}
