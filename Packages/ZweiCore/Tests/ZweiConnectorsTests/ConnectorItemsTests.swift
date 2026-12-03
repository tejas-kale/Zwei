import Foundation
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct ConnectorItemsTests {
    private struct StubXClient: XClient {
        var posts: [XPost] = []
        var listsValue: [XList] = []
        func searchRecentPosts(query: String, maxResults: Int) async throws -> [XPost] { Array(posts.prefix(maxResults)) }
        func userPosts(username: String, maxResults: Int) async throws -> [XPost] { Array(posts.prefix(maxResults)) }
        func bookmarks(maxResults: Int) async throws -> [XPost] { Array(posts.prefix(maxResults)) }
        func lists() async throws -> [XList] { listsValue }
        func listPosts(listID: String, maxResults: Int) async throws -> [XPost] { Array(posts.prefix(maxResults)) }
    }

    private struct StubGitHubClient: GitHubClient {
        var issue: GitHubIssue
        func listRepositories(limit: Int) async throws -> [GitHubRepository] { [] }
        func searchIssues(query: String, limit: Int) async throws -> [GitHubIssue] { [issue] }
        func getIssue(owner: String, repo: String, number: Int) async throws -> GitHubIssue { issue }
        func listNotifications(includeRead: Bool, limit: Int) async throws -> [GitHubNotification] { [] }
    }

    @Test func gmailReadAttachmentReturnsTheAttachmentTextAsAnItem() async throws {
        let message = GmailMessage(
            id: "msg-2", threadID: "thr-2", sender: "Bank <bank@example.com>", subject: "Statement",
            date: "Mon, 1 Dec 2026 09:00:00 +0100", body: "Your statement is attached.",
            attachments: [
                GmailAttachment(name: "statement.csv", mimeType: "text/csv", sizeBytes: 40, attachmentID: "att-csv"),
                GmailAttachment(name: "logo.png", mimeType: "image/png", sizeBytes: 900, attachmentID: "att-png"),
            ])
        let fake = FakeGmailClient(
            messages: [message], attachments: ["att-csv": Data("date,amount\n2026-11-30,42.00\n".utf8)])
        let tool = try #require(GmailTools.tools(client: fake).first { $0.name == "gmail_read_attachment" })
        let context = ToolContext(turn: EntryID())

        let out = try await tool.execute(["message_id": "msg-2", "attachment_name": "Statement.CSV"], context)
        let item = try #require(out.items.first)
        #expect(item.kind == .attachment)
        #expect(item.title == "statement.csv")
        #expect(item.serviceID == "msg-2/attachment/statement.csv")
        #expect(item.fullText.contains("2026-11-30,42.00"))
        #expect(out.citations.count == 1)

        let image = try await tool.execute(["message_id": "msg-2", "attachment_name": "logo.png"], context)
        #expect(image.items.isEmpty)
        #expect(image.text.contains("not a PDF or text file"))

        let missing = try await tool.execute(["message_id": "msg-2", "attachment_name": "invoice.pdf"], context)
        #expect(missing.text.contains("statement.csv, logo.png"))
    }

    @Test func gmailToolsReturnItemDraftsWithDetailsPreviewAndAttachments() async throws {
        let message = GmailMessage(
            id: "msg-1",
            threadID: "thr-1",
            sender: "Alice <alice@example.com>",
            recipients: ["Me <me@example.com>"],
            subject: "Quarterly report",
            date: "Fri, 16 May 2026 10:00:00 +0200",
            snippet: "Attached is the Q2 report.",
            body: "Hi,\n\nAttached is the Q2 report with full numbers.\n\nBest,\nAlice",
            attachments: [
                GmailAttachment(name: "Q2.pdf", mimeType: "application/pdf", sizeBytes: 102_400, attachmentID: "att-q2")
            ]
        )
        let fake = FakeGmailClient(messages: [message])
        let tools = GmailTools.tools(client: fake)
        let context = ToolContext(turn: EntryID())

        let search = try #require(tools.first { $0.name == "gmail_search" })
        let searchOut = try await search.execute(["query": "report"], context)
        #expect(searchOut.items.count == 1)
        #expect(searchOut.items[0].service == .gmail)
        #expect(searchOut.items[0].kind == .email)
        #expect(searchOut.items[0].serviceID == "msg-1")
        #expect(searchOut.items[0].title == "Quarterly report")
        #expect(searchOut.items[0].url?.absoluteString == "https://mail.google.com/mail/u/0/#all/msg-1")

        let read = try #require(tools.first { $0.name == "gmail_read_message" })
        let readOut = try await read.execute(["message_id": "msg-1"], context)
        #expect(readOut.items.count == 1)
        #expect(readOut.items[0].fullText == message.body)
        #expect(readOut.items[0].attachments == [
            ItemAttachment(name: "Q2.pdf", mimeType: "application/pdf", sizeBytes: 102_400, reference: "att-q2")
        ])
    }

    @Test func githubGetIssueKeepsFullBodyAndAllCommentsInItemDraft() async throws {
        let longBody = String(repeating: "Detailed PR explanation line.\n", count: 300) // ~9 KB (> old 4000 char cap)
        let longComment = String(repeating: "Thorough review comment.\n", count: 80) // ~2 KB (> old 1000 char cap)
        let pr = GitHubIssue(
            number: 53,
            title: "Items as cards",
            state: "open",
            isPullRequest: true,
            author: "tejas-kale",
            repository: "tejas-kale/Zwei",
            labels: ["pivot"],
            body: longBody,
            htmlURL: URL(string: "https://github.com/tejas-kale/Zwei/pull/53")!,
            comments: [GitHubComment(author: "reviewer", body: longComment, createdAt: "2026-12-02T12:00:00Z")]
        )
        let tools = GitHubTools.make(client: StubGitHubClient(issue: pr))
        let getIssue = try #require(tools.first { $0.name == "github_get_issue" })
        let out = try await getIssue.execute(["repo": "tejas-kale/Zwei", "number": "53"], ToolContext(turn: EntryID()))

        #expect(out.items.count == 1)
        let draft = try #require(out.items.first)
        #expect(draft.service == .github)
        #expect(draft.kind == .pullRequest)
        #expect(draft.serviceID == "tejas-kale/Zwei#53")
        #expect(draft.url == pr.htmlURL)
        #expect(draft.fullText.contains(longBody))
        #expect(draft.fullText.contains(longComment))
        #expect(draft.preview.count <= ItemPreview.defaultMaxLength)
    }

    @Test func xToolsReturnItemDraftsWithCanonicalURLAndBudgetFooter() async throws {
        let post = XPost(
            id: "999",
            text: "Swift 6.4 is fast and clean.",
            authorUsername: "swiftlang",
            authorName: "Swift Language",
            createdAt: "2026-12-01T09:00:00Z"
        )
        let tools = XTools.make(client: StubXClient(posts: [post]))
        let search = try #require(tools.first { $0.name == "search_x_posts" })
        let out = try await search.execute(["query": "Swift"], ToolContext(turn: EntryID()))

        #expect(out.items.count == 1)
        let draft = try #require(out.items.first)
        #expect(draft.service == .x)
        #expect(draft.kind == .post)
        #expect(draft.serviceID == "999")
        #expect(draft.url == post.canonicalURL)
        #expect(draft.fullText == post.text)
        #expect(out.footer?.contains("Posts read budget:") == true)
    }
}
