import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct GitHubClientTests {
    @Test func notificationPollFollowsAllPagesBeforeReturningCursor() async throws {
        let client = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let page2 = request.url!.query?.contains("page=2") == true
            let id = page2 ? "2" : "1"
            let json = """
                [{"id":"\(id)","reason":"mention","unread":true,"subject":{"title":"Item \(id)","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]
                """
            let headers = page2 ? [:] : ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT", "Link": "<https://api.github.com/notifications?all=false&per_page=100&page=2>; rel=\"next\""]
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        let page = try await client.pollNotifications(lastModified: nil, includeRead: false)
        #expect(page.notifications.map(\.id) == ["1", "2"])
        #expect(page.lastModified == "Tue, 02 Dec 2025 00:00:00 GMT")
    }

    @Test func notificationPollUsesLastModifiedAndKeepsCursorOnNotModified() async throws {
        let client = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            #expect(request.value(forHTTPHeaderField: "If-Modified-Since") == "Mon, 01 Dec 2025 00:00:00 GMT")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil)!)
        }
        let page = try await client.pollNotifications(lastModified: "Mon, 01 Dec 2025 00:00:00 GMT", includeRead: false)
        #expect(page.notifications.isEmpty)
        #expect(page.lastModified == "Mon, 01 Dec 2025 00:00:00 GMT")
    }

    @Test func commitSearchResolvesAtMeToTheTokensLogin() async throws {
        let queries = Mutex<[String]>([])
        let client = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "GET")
            let json: String
            if url.path.hasSuffix("/user") {
                json = #"{"login":"tejas-kale"}"#
            } else {
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
                queries.withLock { $0.append(q ?? "") }
                json = """
                    {"items":[{"sha":"abcdef1234567","html_url":"https://github.com/tejas-kale/Zwei/commit/abcdef1234567",
                    "commit":{"message":"Render notes\\n\\nBody","author":{"name":"Tejas","date":"2026-12-03T10:00:00Z"},
                    "committer":{"name":"Tejas","date":"2026-12-03T10:05:00Z"}},
                    "author":{"login":"tejas-kale"},"repository":{"full_name":"tejas-kale/Zwei"}}]}
                    """
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let commits = try await client.searchCommits(query: "author:@me committer-date:>=2026-12-03", limit: 10)
        #expect(queries.withLock { $0 } == ["author:tejas-kale committer-date:>=2026-12-03"])
        #expect(commits.map(\.repository) == ["tejas-kale/Zwei"])
        #expect(commits.first?.date == "2026-12-03T10:05:00Z")
        #expect(commits.first?.htmlURL.absoluteString == "https://github.com/tejas-kale/Zwei/commit/abcdef1234567")
    }

    @Test func throwsNotConnectedWhenNoTokenStored() async {
        let client = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore()) { _ in
            Issue.record("Should not send HTTP requests without a token")
            throw GitHubClientError.invalidResponse
        }

        await #expect(throws: GitHubClientError.notConnected) {
            _ = try await client.listRepositories(limit: 10)
        }
    }

    @Test func listsRepositoriesAndSearchesIssuesWithReadOnlyGETs() async throws {
        let store = InMemoryGitHubTokenStore(initial: "github_pat_test")
        let recorded = Mutex<[URLRequest]>([])
        let client = LiveGitHubClient(tokenStore: store) { request in
            recorded.withLock { $0.append(request) }
            let url = try #require(request.url)
            let json: String
            if url.path.hasSuffix("/user/repos") {
                json = """
                    [
                      {
                        "id": 1,
                        "full_name": "tejas-kale/Zwei",
                        "description": "Private-first AI chat",
                        "private": true,
                        "language": "Swift",
                        "open_issues_count": 3,
                        "updated_at": "2026-11-29T18:00:00Z",
                        "html_url": "https://github.com/tejas-kale/Zwei"
                      }
                    ]
                    """
            } else if url.path.hasSuffix("/search/issues") {
                json = """
                    {
                      "items": [
                        {
                          "number": 42,
                          "title": "Add GitHub support",
                          "state": "open",
                          "user": { "login": "tejas-kale" },
                          "labels": [{ "name": "enhancement" }],
                          "body": "Read-only GitHub tools.",
                          "updated_at": "2026-11-29T19:00:00Z",
                          "html_url": "https://github.com/tejas-kale/Zwei/pull/42",
                          "repository_url": "https://api.github.com/repos/tejas-kale/Zwei",
                          "pull_request": {}
                        }
                      ]
                    }
                    """
            } else {
                json = "[]"
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }

        let repos = try await client.listRepositories(limit: 10)
        #expect(repos.count == 1)
        #expect(repos[0].fullName == "tejas-kale/Zwei")
        #expect(repos[0].isPrivate == true)
        #expect(repos[0].language == "Swift")

        let issues = try await client.searchIssues(query: "is:pr is:open", limit: 10)
        #expect(issues.count == 1)
        #expect(issues[0].number == 42)
        #expect(issues[0].isPullRequest == true)
        #expect(issues[0].repository == "tejas-kale/Zwei")
        #expect(issues[0].labels == ["enhancement"])

        let requests = recorded.withLock { $0 }
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.httpMethod == "GET" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer github_pat_test" })
    }
}
