import Foundation
import ZweiDomain

/// Builds Zwei's read-only GitHub ``ChatTool``s on top of any ``GitHubClient``.
///
/// All GitHub tools are strictly read-only and emit structured ``ItemDraft``s for Source.
public enum GitHubTools {
    /// System-prompt guidance included when GitHub tools are registered.
    public static let citationGuidance =
        "When you answer using GitHub repositories, issues, pull requests or notifications, always include the canonical https://github.com/... link for each item you cite."

    private static let notConnectedMessage =
        "GitHub is not connected. Add a read-only Personal Access Token in Settings → Connections to read repositories, issues, PRs, or notifications."

    /// Returns the five read-only GitHub tools.
    public static func make(client: any GitHubClient) -> [ChatTool] {
        [
            ChatTool(
                name: "github_list_repos",
                description:
                    "List the user's recently updated GitHub repositories (read-only). Include each repository's https://github.com/... link when answering.",
                parameters: [:]
            ) { _ in
                await runGitHub {
                    let repos = try await client.listRepositories(limit: 20)
                    return ChatToolOutput(
                        text: formatRepositories(repos),
                        items: repos.map(itemDraft(from:))
                    )
                }
            },
            ChatTool(
                name: "github_search_issues",
                description:
                    "Search GitHub issues and pull requests (read-only). Supports GitHub qualifiers like 'is:pr is:open author:@me', 'is:issue assignee:@me', 'repo:owner/name query', or a time window such as 'is:pr involves:@me updated:>=2026-12-03T08:00:00Z'. Returns at most 30 results: narrow the query or window if you need more.",
                parameters: [
                    "query": "GitHub issue/PR search query (e.g. 'is:pr is:open author:@me' or 'repo:owner/name bug')"
                ]
            ) { arguments in
                let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    return ChatToolOutput(text: "Please provide a non-empty GitHub search query.")
                }
                return await runGitHub {
                    let issues = try await client.searchIssues(query: query, limit: 30)
                    return ChatToolOutput(
                        text: formatIssues(issues),
                        items: issues.map(itemDraft(from:))
                    )
                }
            },
            ChatTool(
                name: "github_search_commits",
                description:
                    "Search commits on the default branches of GitHub repositories (read-only), newest first. Use for questions about commits or work done, e.g. 'author:@me committer-date:>=2026-12-03T08:00:00Z' or 'repo:owner/name committer-date:>=2026-12-01'. Returns at most 50 commits with links.",
                parameters: [
                    "query": "GitHub commit search query; needs at least one qualifier such as author:@me, repo:owner/name or committer-date:>=YYYY-MM-DD"
                ]
            ) { arguments in
                let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    return ChatToolOutput(text: "Please provide a non-empty GitHub commit search query.")
                }
                return await runGitHub {
                    let commits = try await client.searchCommits(query: query, limit: 50)
                    return ChatToolOutput(text: formatCommits(commits))
                }
            },
            ChatTool(
                name: "github_get_issue",
                description:
                    "Read a specific GitHub issue or pull request, including its description and comments (read-only). Returns details, a preview and an Item ID; call read_item(id, page) if you need more of the description or comments.",
                parameters: [
                    "repo": "Repository in 'owner/name' format",
                    "number": "Issue or pull request number (e.g. '42')",
                ]
            ) { arguments in
                let repoText = (arguments["repo"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let numberText = (arguments["number"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t"))
                let parts = repoText.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                    return ChatToolOutput(text: "Please provide repo in 'owner/name' format.")
                }
                guard let number = Int(numberText), number > 0 else {
                    return ChatToolOutput(text: "Please provide a valid positive issue or PR number.")
                }
                return await runGitHub {
                    let issue = try await client.getIssue(owner: parts[0], repo: parts[1], number: number)
                    return ChatToolOutput(
                        text: formatIssueDetail(issue),
                        items: [itemDraft(from: issue)]
                    )
                }
            },
            ChatTool(
                name: "github_list_notifications",
                description:
                    "List the user's unread GitHub notifications (read-only). Pass include_read='true' to include read notifications.",
                parameters: [
                    "include_read": "'false' for unread only (recommended), or 'true' to include read notifications"
                ]
            ) { arguments in
                let includeRead = (arguments["include_read"] ?? "false")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == "true"
                return await runGitHub {
                    let notifications = try await client.listNotifications(includeRead: includeRead, limit: 20)
                    return ChatToolOutput(
                        text: formatNotifications(notifications),
                        items: notifications.map(itemDraft(from:))
                    )
                }
            },
        ]
    }

    private static func runGitHub(_ action: () async throws -> ChatToolOutput) async -> ChatToolOutput {
        do {
            return try await action()
        } catch GitHubClientError.notConnected {
            return ChatToolOutput(text: notConnectedMessage)
        } catch let error as GitHubClientError {
            return ChatToolOutput(text: "GitHub error: \(error.localizedDescription)")
        } catch {
            return ChatToolOutput(text: "GitHub error: \(error.localizedDescription)")
        }
    }

    private static func itemDraft(from repo: GitHubRepository) -> ItemDraft {
        let visibility = repo.isPrivate ? "Private" : "Public"
        var details: [ItemDetail] = [
            ItemDetail(label: "Visibility", value: visibility),
            ItemDetail(label: "Open issues", value: String(repo.openIssuesCount)),
        ]
        if let language = repo.language, !language.isEmpty {
            details.append(ItemDetail(label: "Language", value: language))
        }
        if let updated = repo.updatedAt, !updated.isEmpty {
            details.append(ItemDetail(label: "Updated", value: updated))
        }
        let subtitleParts = [visibility, repo.language, "\(repo.openIssuesCount) open issues"].compactMap { $0 }
        let description = repo.description ?? ""
        return ItemDraft(
            service: .github,
            kind: .repository,
            serviceID: "repo:\(repo.id)",
            title: repo.fullName,
            subtitle: subtitleParts.joined(separator: " · "),
            details: details,
            preview: ItemPreview.make(from: description, fallback: subtitleParts.joined(separator: " · ")),
            fullText: description.isEmpty ? "\(repo.fullName) (\(subtitleParts.joined(separator: " · ")))" : description,
            url: repo.htmlURL
        )
    }

    private static func itemDraft(from issue: GitHubIssue) -> ItemDraft {
        let kindLabel = issue.isPullRequest ? "PR" : "Issue"
        let repoPart = issue.repository.map { "\($0)#\(issue.number)" } ?? "#\(issue.number)"
        var details: [ItemDetail] = [
            ItemDetail(label: "Type", value: kindLabel),
            ItemDetail(label: "State", value: issue.state),
            ItemDetail(label: "Author", value: "@\(issue.author)"),
        ]
        if let repo = issue.repository {
            details.append(ItemDetail(label: "Repository", value: repo))
        }
        if !issue.labels.isEmpty {
            details.append(ItemDetail(label: "Labels", value: issue.labels.joined(separator: ", ")))
        }
        if let updated = issue.updatedAt, !updated.isEmpty {
            details.append(ItemDetail(label: "Updated", value: updated))
        }

        let fullText = fullIssueText(issue)
        let previewSource = issue.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ItemDraft(
            service: .github,
            kind: issue.isPullRequest ? .pullRequest : .issue,
            serviceID: repoPart,
            title: "\(repoPart): \(issue.title)",
            subtitle: "\(kindLabel) · \(issue.state) · @\(issue.author)",
            details: details,
            preview: ItemPreview.make(from: previewSource, fallback: fullText),
            fullText: fullText,
            url: issue.htmlURL
        )
    }

    private static func itemDraft(from item: GitHubNotification) -> ItemDraft {
        let status = item.unread ? "unread" : "read"
        var details: [ItemDetail] = [
            ItemDetail(label: "Repository", value: item.repository),
            ItemDetail(label: "Type", value: item.subjectType),
            ItemDetail(label: "Reason", value: item.reason),
            ItemDetail(label: "Status", value: status),
        ]
        if let updated = item.updatedAt, !updated.isEmpty {
            details.append(ItemDetail(label: "Updated", value: updated))
        }
        let summary = "\(item.repository): \(item.subjectTitle) (\(item.reason), \(status))"
        return ItemDraft(
            service: .github,
            kind: .notification,
            serviceID: "notification:\(item.id)",
            title: item.subjectTitle,
            subtitle: "\(item.repository) · \(item.subjectType) · \(item.reason)",
            details: details,
            preview: ItemPreview.make(from: summary),
            fullText: summary,
            url: item.htmlURL
        )
    }

    private static func fullIssueText(_ issue: GitHubIssue) -> String {
        var sections: [String] = []
        if let body = issue.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append(body)
        }
        if !issue.comments.isEmpty {
            let rendered = issue.comments.map { comment in
                let datePart = comment.createdAt.map { " (\($0))" } ?? ""
                return "@\(comment.author)\(datePart):\n\(comment.body)"
            }.joined(separator: "\n\n")
            sections.append("Comments (\(issue.comments.count)):\n\(rendered)")
        }
        return sections.isEmpty ? issue.title : sections.joined(separator: "\n\n")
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

    private static func formatCommits(_ commits: [GitHubCommit]) -> String {
        guard !commits.isEmpty else { return "No matching GitHub commits found." }
        return commits.map { commit in
            let headline = commit.message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? commit.message
            let date = commit.date.map { " · \($0)" } ?? ""
            return "- \(commit.repository) \(commit.sha.prefix(7)): \(headline) (by @\(commit.author)\(date))\n  Link: \(commit.htmlURL.absoluteString)"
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
        let bodyText = fullIssueText(issue)
        if !bodyText.isEmpty {
            sections.append("\n\(bodyText)")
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
