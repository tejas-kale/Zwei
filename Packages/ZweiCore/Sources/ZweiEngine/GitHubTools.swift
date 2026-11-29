import Foundation
import ZweiDomain

/// Builds Zwei's read-only GitHub ``ChatTool``s on top of any ``GitHubClient``.
///
/// All GitHub tools are strictly read-only and declare `outputTier: .p1` because they can return private repository
/// metadata, issues, pull requests, and notifications.
public enum GitHubTools {
    /// System-prompt guidance included when GitHub tools are registered.
    public static let citationGuidance =
        "When you answer using GitHub repositories, issues, pull requests or notifications, always include the canonical https://github.com/... link for each item you used."

    private static let notConnectedMessage =
        "GitHub is not connected. Add a read-only Personal Access Token in Settings → Connections to read repositories, issues, PRs, or notifications."

    /// Returns the four read-only GitHub tools.
    public static func make(client: any GitHubClient) -> [ChatTool] {
        [
            ChatTool(
                name: "github_list_repos",
                description:
                    "List the user's recently updated GitHub repositories (read-only). Include each repository's https://github.com/... link when answering.",
                parameters: [:],
                outputTier: .p1
            ) { _ in
                await runGitHub {
                    let repos = try await client.listRepositories(limit: 20)
                    return formatRepositories(repos)
                }
            },
            ChatTool(
                name: "github_search_issues",
                description:
                    "Search GitHub issues and pull requests (read-only). Supports GitHub qualifiers like 'is:pr is:open author:@me', 'is:issue assignee:@me', or 'repo:owner/name query'.",
                parameters: [
                    "query": "GitHub issue/PR search query (e.g. 'is:pr is:open author:@me' or 'repo:owner/name bug')"
                ],
                outputTier: .p1
            ) { arguments in
                let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else { return "Please provide a non-empty GitHub search query." }
                return await runGitHub {
                    let issues = try await client.searchIssues(query: query, limit: 15)
                    return formatIssues(issues)
                }
            },
            ChatTool(
                name: "github_get_issue",
                description:
                    "Read a specific GitHub issue or pull request, including its description and recent comments (read-only).",
                parameters: [
                    "repo": "Repository in 'owner/name' format",
                    "number": "Issue or pull request number (e.g. '42')",
                ],
                outputTier: .p1
            ) { arguments in
                let repoText = (arguments["repo"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let numberText = (arguments["number"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t"))
                let parts = repoText.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                    return "Please provide repo in 'owner/name' format."
                }
                guard let number = Int(numberText), number > 0 else {
                    return "Please provide a valid positive issue or PR number."
                }
                return await runGitHub {
                    let issue = try await client.getIssue(owner: parts[0], repo: parts[1], number: number)
                    return formatIssueDetail(issue)
                }
            },
            ChatTool(
                name: "github_list_notifications",
                description:
                    "List the user's unread GitHub notifications (read-only). Pass include_read='true' to include read notifications.",
                parameters: [
                    "include_read": "'false' for unread only (recommended), or 'true' to include read notifications"
                ],
                outputTier: .p1
            ) { arguments in
                let includeRead = (arguments["include_read"] ?? "false")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == "true"
                return await runGitHub {
                    let notifications = try await client.listNotifications(includeRead: includeRead, limit: 20)
                    return formatNotifications(notifications)
                }
            },
        ]
    }

    private static func runGitHub(_ action: () async throws -> String) async -> String {
        do {
            return try await action()
        } catch GitHubClientError.notConnected {
            return notConnectedMessage
        } catch let error as GitHubClientError {
            return "GitHub error: \(error.localizedDescription)"
        } catch {
            return "GitHub error: \(error.localizedDescription)"
        }
    }

    private static func formatRepositories(_ repos: [GitHubRepository]) -> String {
        guard !repos.isEmpty else { return "No GitHub repositories found." }
        return repos.map { repo in
            let visibility = repo.isPrivate ? "private" : "public"
            let lang = repo.language.map { " · \($0)" } ?? ""
            let desc = repo.description.flatMap { $0.isEmpty ? nil : "\n  \($0)" } ?? ""
            return "- \(repo.fullName) (\(visibility)\(lang), \(repo.openIssuesCount) open issues)\(desc)\n  Link: \(repo.htmlURL.absoluteString)"
        }.joined(separator: "\n")
    }

    private static func formatIssues(_ issues: [GitHubIssue]) -> String {
        guard !issues.isEmpty else { return "No matching GitHub issues or pull requests found." }
        return issues.map { issue in
            let kind = issue.isPullRequest ? "PR" : "Issue"
            let repoPart = issue.repository.map { "\($0)#\(issue.number)" } ?? "#\(issue.number)"
            let labels = issue.labels.isEmpty ? "" : " [\(issue.labels.joined(separator: ", "))]"
            return "- [\(kind) · \(issue.state)] \(repoPart): \(issue.title) (by @\(issue.author))\(labels)\n  Link: \(issue.htmlURL.absoluteString)"
        }.joined(separator: "\n")
    }

    private static func formatIssueDetail(_ issue: GitHubIssue) -> String {
        let kind = issue.isPullRequest ? "Pull Request" : "Issue"
        let repoPart = issue.repository.map { "\($0)#\(issue.number)" } ?? "#\(issue.number)"
        var sections: [String] = [
            "\(kind) \(repoPart): \(issue.title)",
            "State: \(issue.state) · Author: @\(issue.author)",
            "Link: \(issue.htmlURL.absoluteString)",
        ]
        if !issue.labels.isEmpty {
            sections.append("Labels: \(issue.labels.joined(separator: ", "))")
        }
        if let body = issue.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("\nDescription:\n\(body.prefix(4000))")
        }
        if !issue.comments.isEmpty {
            let rendered = issue.comments.map { comment in
                let datePart = comment.createdAt.map { " (\($0))" } ?? ""
                return "@\(comment.author)\(datePart):\n\(comment.body.prefix(1000))"
            }.joined(separator: "\n\n")
            sections.append("\nComments (\(issue.comments.count)):\n\(rendered)")
        }
        return sections.joined(separator: "\n")
    }

    private static func formatNotifications(_ notifications: [GitHubNotification]) -> String {
        guard !notifications.isEmpty else { return "No GitHub notifications found." }
        return notifications.map { item in
            let unreadTag = item.unread ? "unread" : "read"
            let link = item.htmlURL.map { "\n  Link: \($0.absoluteString)" } ?? ""
            return "- [\(item.subjectType) · \(item.reason) · \(unreadTag)] \(item.repository): \(item.subjectTitle)\(link)"
        }.joined(separator: "\n")
    }
}
