import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct GitHubClientTests {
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
