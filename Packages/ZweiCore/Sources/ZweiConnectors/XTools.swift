import Foundation
import Synchronization
import ZweiDomain

/// Builds Zwei's read-only X tools (`ChatTool`s), enforcing a per-request posts-read cap and emitting ``ItemDraft``s.
///
/// Zwei never exposes write tools for X (no posting, replying, liking, or modifying lists/bookmarks).
public enum XTools {
    /// Default maximum number of X posts read per user request.
    public static let defaultPostsReadCap = 25

    /// System-prompt guidance included when X tools are registered.
    public static let citationGuidance =
        "Do not search X by default for general web questions. Only use search_x_posts when the user explicitly asks "
        + "to search X or Twitter, or when google_search does not return a satisfactory answer. When you answer using "
        + "posts from X, always include the canonical https://x.com/.../status/... link for each post you cite."

    private static let citationInstruction =
        "When answering, link to the posts you used with their canonical https://x.com/... URLs."

    /// Returns the four read-only X tools backed by `client`, sharing one per-request posts-read budget.
    public static func make(
        client: any XClient,
        postsReadCap: @escaping @Sendable () -> Int = { defaultPostsReadCap }
    ) -> [ChatTool] {
        let budget = XReadBudget(cap: postsReadCap)
        return [
            ChatTool(
                name: "search_x_posts",
                description:
                    "Search recent public posts on X matching a query. Read-only. Do not use this for general web "
                    + "searches; only call it when the user explicitly asks to search X or when google_search did not "
                    + "return a satisfactory answer. \(citationInstruction)",
                parameters: [
                    "query": "Search query for recent public posts on X"
                ]
            ) { arguments, context in
                let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    return ChatToolOutput(text: "Please provide a non-empty search query.")
                }
                return try await readWithBudget(budget: budget, requestID: context.turn) { limit in
                    try await client.searchRecentPosts(query: query, maxResults: limit)
                }
            },
            ChatTool(
                name: "read_x_user_posts",
                description:
                    "Read a user's recent public posts on X. Read-only. \(citationInstruction)",
                parameters: [
                    "username": "X username, with or without a leading @"
                ]
            ) { arguments, context in
                let username = (arguments["username"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !username.isEmpty else {
                    return ChatToolOutput(text: "Please provide an X username.")
                }
                return try await readWithBudget(budget: budget, requestID: context.turn) { limit in
                    try await client.userPosts(username: username, maxResults: limit)
                }
            },
            ChatTool(
                name: "read_x_bookmarks",
                description:
                    "Read posts from the owner's personal X bookmarks. Read-only. \(citationInstruction)",
                parameters: [:]
            ) { _, context in
                try await readWithBudget(budget: budget, requestID: context.turn) { limit in
                    try await client.bookmarks(maxResults: limit)
                }
            },
            ChatTool(
                name: "read_x_list_posts",
                description:
                    "Read recent posts from one of the owner's X lists, or list available lists when left blank. Read-only. \(citationInstruction)",
                parameters: [
                    "list": "Name or ID of one of your X lists, or empty string to list your lists"
                ]
            ) { arguments, context in
                let requested = (arguments["list"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    let lists = try await client.lists()
                    if requested.isEmpty {
                        return ChatToolOutput(
                            text: formatLists(lists),
                            items: lists.map(itemDraft(from:))
                        )
                    }
                    guard let matched = matchList(requested, in: lists) else {
                        return ChatToolOutput(text: "No X list matched '\(requested)'.\n\(formatLists(lists))")
                    }
                    return try await readWithBudget(budget: budget, requestID: context.turn) { limit in
                        try await client.listPosts(listID: matched.id, maxResults: limit)
                    }
                } catch XClientError.notConnected, XOAuthError.notConnected {
                    return ChatToolOutput(text: notConnectedMessage)
                } catch let error as XOAuthError {
                    return ChatToolOutput(text: "X error: \(error.localizedDescription)")
                } catch let error as XClientError {
                    return ChatToolOutput(text: "X error: \(error.localizedDescription)")
                }
            },
        ]
    }

    private static let notConnectedMessage =
        "X is not connected. Connect your X account in Settings to read posts, bookmarks or lists."

    private static func readWithBudget(
        budget: XReadBudget,
        requestID: EntryID,
        fetch: (_ maxResults: Int) async throws -> [XPost]
    ) async throws -> ChatToolOutput {
        let (reserved, cap) = budget.reserve(for: requestID)
        guard reserved > 0 else {
            return ChatToolOutput(
                text: "X posts-read cap reached (\(cap) posts per request). Answer using the posts already read.")
        }
        do {
            let posts = try await fetch(reserved)
            let kept = Array(posts.prefix(reserved))
            budget.refund(reserved - kept.count, for: requestID)
            let remaining = budget.remaining(for: requestID)
            guard !kept.isEmpty else {
                return ChatToolOutput(text: "No matching posts found.")
            }
            let budgetNote = "Posts read budget: \(cap - remaining)/\(cap) used for this request. \(citationInstruction)"
            return ChatToolOutput(
                text: formatPosts(kept, budgetNote: budgetNote),
                items: kept.map(itemDraft(from:)),
                footer: budgetNote
            )
        } catch XClientError.notConnected, XOAuthError.notConnected {
            budget.refund(reserved, for: requestID)
            return ChatToolOutput(text: notConnectedMessage)
        } catch let error as XOAuthError {
            budget.refund(reserved, for: requestID)
            return ChatToolOutput(text: "X error: \(error.localizedDescription)")
        } catch let error as XClientError {
            budget.refund(reserved, for: requestID)
            return ChatToolOutput(text: "X error: \(error.localizedDescription)")
        } catch {
            budget.refund(reserved, for: requestID)
            throw error
        }
    }

    private static func itemDraft(from post: XPost) -> ItemDraft {
        let handle = post.authorUsername.isEmpty ? "unknown" : "@\(post.authorUsername)"
        let title: String =
            if let name = post.authorName, !name.isEmpty {
                "\(name) (\(handle))"
            } else {
                handle
            }
        var details: [ItemDetail] = [
            ItemDetail(label: "Author", value: handle),
            ItemDetail(label: "Post ID", value: post.id),
        ]
        if let createdAt = post.createdAt, !createdAt.isEmpty {
            details.append(ItemDetail(label: "Posted", value: createdAt))
        }
        return ItemDraft(
            service: .x,
            kind: .post,
            serviceID: post.id,
            title: title,
            subtitle: post.createdAt,
            details: details,
            preview: ItemPreview.make(from: post.text),
            fullText: post.text,
            url: post.canonicalURL
        )
    }

    private static func itemDraft(from list: XList) -> ItemDraft {
        let description = list.description ?? ""
        return ItemDraft(
            service: .x,
            kind: .list,
            serviceID: "list:\(list.id)",
            title: list.name,
            details: [ItemDetail(label: "List ID", value: list.id)],
            preview: ItemPreview.make(from: description, fallback: list.name),
            fullText: description.isEmpty ? list.name : description
        )
    }

    private static func matchList(_ query: String, in lists: [XList]) -> XList? {
        if let byID = lists.first(where: { $0.id == query }) { return byID }
        if let exact = lists.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return exact }
        return lists.first(where: { $0.name.localizedCaseInsensitiveContains(query) })
    }

    private static func formatLists(_ lists: [XList]) -> String {
        guard !lists.isEmpty else { return "You have no X lists." }
        let lines = lists.map { list -> String in
            if let description = list.description, !description.isEmpty {
                return "- \(list.name) (id: \(list.id)): \(description)"
            }
            return "- \(list.name) (id: \(list.id))"
        }
        return "Your X lists:\n" + lines.joined(separator: "\n")
    }

    private static func formatPosts(_ posts: [XPost], budgetNote: String) -> String {
        guard !posts.isEmpty else { return "No matching posts found." }
        let lines = posts.map { post -> String in
            let author = post.authorUsername.isEmpty ? "unknown" : "@\(post.authorUsername)"
            let datePart = post.createdAt.map { " (\($0))" } ?? ""
            return "- \(author)\(datePart): \(post.text)\n  Link: \(post.canonicalURL.absoluteString)"
        }
        return lines.joined(separator: "\n") + "\n\n\(budgetNote)"
    }
}

/// Thread-safe per-request posts-read budget shared across all X tools.
private final class XReadBudget: Sendable {
    private let capProvider: @Sendable () -> Int
    private let usedByRequest = Mutex<[EntryID: Int]>([:])

    init(cap: @escaping @Sendable () -> Int) {
        self.capProvider = cap
    }

    /// Reserves all remaining slots for `requestID` and returns `(reserved, cap)`.
    func reserve(for requestID: EntryID) -> (reserved: Int, cap: Int) {
        let cap = max(0, capProvider())
        let reserved = usedByRequest.withLock { table -> Int in
            let used = table[requestID, default: 0]
            let available = max(0, cap - used)
            table[requestID] = used + available
            return available
        }
        return (reserved, cap)
    }

    /// Refunds unused slots back to `requestID`'s budget.
    func refund(_ count: Int, for requestID: EntryID) {
        guard count > 0 else { return }
        usedByRequest.withLock { table in
            table[requestID] = max(0, table[requestID, default: 0] - count)
        }
    }

    func remaining(for requestID: EntryID) -> Int {
        let cap = max(0, capProvider())
        return usedByRequest.withLock { table in
            max(0, cap - table[requestID, default: 0])
        }
    }
}
