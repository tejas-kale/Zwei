import Foundation
import Testing
import ZweiDomain
import ZweiEngine

@Suite struct GitHubToolsTests {
    private struct StubGitHubClient: GitHubClient {
        var repos: [GitHubRepository] = []
        var issues: [GitHubIssue] = []
        var issueDetail: GitHubIssue?
        var notifications: [GitHubNotification] = []
        var error: (any Error)?

        func listRepositories(limit: Int) async throws -> [GitHubRepository] {
            if let error { throw error }
            return Array(repos.prefix(limit))
        }

        func searchIssues(query: String, limit: Int) async throws -> [GitHubIssue] {
            if let error { throw error }
            return Array(issues.prefix(limit))
        }

        func getIssue(owner: String, repo: String, number: Int) async throws -> GitHubIssue {
            if let error { throw error }
            if let issueDetail { return issueDetail }
            throw GitHubClientError.httpError(statusCode: 404, detail: "Not Found")
        }

        func listNotifications(includeRead: Bool, limit: Int) async throws -> [GitHubNotification] {
            if let error { throw error }
            return Array(notifications.prefix(limit))
        }
    }

    @Test func allGitHubToolsAreReadOnlyAndP1() {
        let tools = GitHubTools.make(client: StubGitHubClient())
        #expect(tools.map(\.name) == [
            "github_list_repos",
            "github_search_issues",
            "github_get_issue",
            "github_list_notifications",
        ])
        #expect(tools.allSatisfy { $0.outputTier == .p1 })
    }

    @Test func toolsFormatRepositoriesIssuesAndNotConnectedCleanly() async throws {
        let context = ToolContext(requestID: MessageID(), chatID: ChatID())
        let repo = GitHubRepository(
            id: 1,
            fullName: "tejas-kale/Zwei",
            description: "Private-first AI chat",
            isPrivate: true,
            language: "Swift",
            openIssuesCount: 2,
            htmlURL: URL(string: "https://github.com/tejas-kale/Zwei")!
        )
        let issue = GitHubIssue(
            number: 7,
            title: "Fix markdown",
            state: "open",
            isPullRequest: false,
            author: "tejas-kale",
            repository: "tejas-kale/Zwei",
            labels: ["bug"],
            body: "Bold text not rendered",
            htmlURL: URL(string: "https://github.com/tejas-kale/Zwei/issues/7")!,
            comments: [GitHubComment(author: "reviewer", body: "Looks good")]
        )
        let tools = GitHubTools.make(client: StubGitHubClient(repos: [repo], issues: [issue], issueDetail: issue))

        let listRepos = try #require(tools.first { $0.name == "github_list_repos" })
        let repoOutput = try await listRepos.execute([:], context)
        #expect(repoOutput.text.contains("tejas-kale/Zwei"))
        #expect(repoOutput.text.contains("https://github.com/tejas-kale/Zwei"))

        let getIssue = try #require(tools.first { $0.name == "github_get_issue" })
        let issueOutput = try await getIssue.execute(["repo": "tejas-kale/Zwei", "number": "7"], context)
        #expect(issueOutput.text.contains("Fix markdown"))
        #expect(issueOutput.text.contains("Looks good"))

        let disconnectedTools = GitHubTools.make(client: StubGitHubClient(error: GitHubClientError.notConnected))
        let disconnectedList = try #require(disconnectedTools.first { $0.name == "github_list_repos" })
        let disconnectedOutput = try await disconnectedList.execute([:], context)
        #expect(disconnectedOutput.text.contains("GitHub is not connected"))
    }
}
