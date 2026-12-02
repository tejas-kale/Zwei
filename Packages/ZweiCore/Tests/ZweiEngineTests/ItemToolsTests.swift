import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct ItemToolsTests {
    private struct StubGitHubClient: GitHubClient {
        var issue: GitHubIssue
        func listRepositories(limit: Int) async throws -> [GitHubRepository] { [] }
        func searchIssues(query: String, limit: Int) async throws -> [GitHubIssue] { [issue] }
        func getIssue(owner: String, repo: String, number: Int) async throws -> GitHubIssue { issue }
        func listNotifications(includeRead: Bool, limit: Int) async throws -> [GitHubNotification] { [] }
    }

    @Test func connectorToolCallWritesToolCallAndItemEntriesAboveReplyAndDeduplicatesContent() async throws {
        let email = GmailMessage(
            id: "msg-42",
            threadID: "thr-42",
            sender: "Alice <alice@example.com>",
            recipients: ["Me <me@example.com>"],
            subject: "Project kickoff",
            date: "Mon, 18 May 2026 09:00:00 +0200",
            snippet: "Kickoff starts at 10am.",
            body: "Kickoff starts at 10am.\n\nPlease review the attached agenda before we meet.",
            attachments: [
                GmailAttachment(name: "agenda.pdf", mimeType: "application/pdf", sizeBytes: 24_576, attachmentID: "att-1")
            ]
        )
        let fake = FakeGmailClient(messages: [email])
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("gmail_read_message", ["message_id": "msg-42"]),
            .text("Kickoff starts at 10am."),
            // Second turn reads the exact same message version again.
            .toolCall("gmail_read_message", ["message_id": "msg-42"]),
            .text("Still 10am.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: GmailTools.tools(client: fake))

        let message1 = try await harness.engine.send("When is kickoff?")
        let reply1 = try await harness.settledReply(number: 1)

        // Source order: message -> toolCall -> item -> reply.
        let entries = try harness.source.newest(20)
        #expect(entries.map(\.kind) == [.message, .toolCall, .item, .reply])

        let toolCall = entries[1]
        let itemEntry = entries[2]
        #expect(toolCall.target == message1.id)
        #expect(toolCall.toolCall?.toolName == "gmail_read_message")
        #expect(itemEntry.target == toolCall.id)
        #expect(itemEntry.item?.service == .gmail)
        #expect(itemEntry.item?.serviceID == "msg-42")
        #expect(itemEntry.item?.title == "Project kickoff")
        #expect(itemEntry.item?.url?.absoluteString == "https://mail.google.com/mail/u/0/#all/msg-42")
        #expect(itemEntry.item?.attachments == [
            ItemAttachment(name: "agenda.pdf", mimeType: "application/pdf", sizeBytes: 24_576, reference: "att-1")
        ])

        // ChatTimeline folds the item onto its tool call, sitting above the reply.
        let timeline = ChatTimeline(entries)
        #expect(timeline.entries.map(\.id) == [message1.id, toolCall.id, reply1.id])
        #expect(timeline.items(for: toolCall.id).map(\.id) == [itemEntry.id])

        // Model received details, preview and the Item ID.
        let toolOutput = gemini.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(toolOutput.contains("Item ID: \(itemEntry.id)"))
        #expect(toolOutput.contains("Project kickoff"))
        #expect(toolOutput.contains("agenda.pdf"))

        // Second turn fetching the same email version creates a second Item entry sharing ONE stored ItemContent.
        _ = try await harness.engine.send("Check again")
        _ = try await harness.settledReply(number: 2)

        let storedVersions = try harness.source.itemContents(service: .gmail, serviceID: "msg-42")
        #expect(storedVersions.count == 1)
        #expect(storedVersions[0].text == email.body)
    }

    @Test func toolReturnsPreviewAndReadItemReturns8KTokenPages() async throws {
        // Build a ~75 KB PR body (3 pages at 32,000 chars/page) with unique markers on page 1 and page 2.
        let page1Text = "PAGE_ONE_HEADER\n" + String(repeating: "alpha beta gamma delta line.\n", count: 1_150)
        let page2Text = "PAGE_TWO_SECRET_TOKEN_ZEBRA\n" + String(repeating: "epsilon zeta eta theta line.\n", count: 1_150)
        let page3Text = "PAGE_THREE_TAIL\n" + String(repeating: "iota kappa lambda mu line.\n", count: 400)
        let fullBody = page1Text + page2Text + page3Text

        let pr = GitHubIssue(
            number: 53,
            title: "Large PR",
            state: "open",
            isPullRequest: true,
            author: "tejas-kale",
            repository: "tejas-kale/Zwei",
            body: fullBody,
            htmlURL: URL(string: "https://github.com/tejas-kale/Zwei/pull/53")!
        )
        let gemini = ScriptedProvider.gemini()
        // First turn fetches the PR (receives preview + Item ID, NOT the full 75 KB body).
        gemini.script(
            .toolCall("github_get_issue", ["repo": "tejas-kale/Zwei", "number": "53"]),
            .text("Fetched the PR preview.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: GitHubTools.make(client: StubGitHubClient(issue: pr)))

        _ = try await harness.engine.send("Inspect PR 53")
        _ = try await harness.settledReply(number: 1)

        let itemEntry = try #require(try harness.source.newest(10).first { $0.kind == .item })
        let initialToolOutput = gemini.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(initialToolOutput.contains("Item ID: \(itemEntry.id)"))
        #expect(initialToolOutput.contains("read_item"))
        // The tool result itself did NOT dump page 2's secret into context.
        #expect(!initialToolOutput.contains("PAGE_TWO_SECRET_TOKEN_ZEBRA"))

        // Full-text search in SourceStore STILL finds the Item entry by the keyword deep on page 2!
        let searchHits = try harness.source.search("PAGE_TWO_SECRET_TOKEN_ZEBRA", limit: 5)
        #expect(searchHits.map(\.id) == [itemEntry.id])

        // Second turn calls read_item(id, page: "2") and receives page 2 containing the secret.
        gemini.script(
            .toolCall("read_item", ["id": itemEntry.id.description, "page": "2"]),
            .text("Found PAGE_TWO_SECRET_TOKEN_ZEBRA on page 2.")
        )
        _ = try await harness.engine.send("Read page 2 of that PR")
        let reply2 = try await harness.settledReply(number: 2)
        #expect(reply2.status == .complete)

        let readItemOutputs = gemini.requests.flatMap(\.toolResults).filter { $0.contains("Page 2 of") }
        #expect(readItemOutputs.count == 1)
        #expect(readItemOutputs[0].contains("PAGE_TWO_SECRET_TOKEN_ZEBRA"))
        #expect(readItemOutputs[0].contains("Page 2 of 3"))
    }

    @Test func readItemHandles256KBTruncationOutOfRangePageAndUnknownID() async throws {
        let hugeBody = String(repeating: "Long email body sentence for truncation test.\n", count: 7_000) // > 300 KB
        let hugeEmail = GmailMessage(
            id: "msg-huge",
            threadID: "thr-huge",
            sender: "Logs <logs@example.com>",
            subject: "Nightly log dump",
            date: "Tue, 19 May 2026 03:00:00 +0200",
            body: hugeBody
        )
        let fake = FakeGmailClient(messages: [hugeEmail])
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("gmail_read_message", ["message_id": "msg-huge"]),
            .text("Fetched huge email.")
        )
        let harness = try await EngineHarness.make(
            providers: [gemini], tools: GmailTools.tools(client: fake))

        _ = try await harness.engine.send("Read the nightly log")
        _ = try await harness.settledReply(number: 1)

        let itemEntry = try #require(try harness.source.newest(10).first { $0.kind == .item })
        #expect(itemEntry.item?.isTruncated == true)
        let versionID = try #require(itemEntry.item?.versionID)
        let stored = try #require(try harness.source.itemContent(for: versionID))
        #expect(stored.isTruncated)
        #expect(stored.byteCount <= ItemContent.maxBytes)
        #expect(stored.syncsAsCloudKitAsset)

        gemini.script(
            .toolCall("read_item", ["id": itemEntry.id.description, "page": "1"]),
            .toolCall("read_item", ["id": itemEntry.id.description, "page": "99"]),
            .toolCall("read_item", ["id": "00000000-0000-0000-0000-000000000000", "page": "1"]),
            .text("Checked truncation and errors.")
        )
        _ = try await harness.engine.send("Check page 1, page 99, and missing id")
        _ = try await harness.settledReply(number: 2)

        let outputs = gemini.requests.flatMap(\.toolResults)
        #expect(outputs.contains { $0.localizedCaseInsensitiveContains("cut at 256 KB") && $0.contains("Page 1 of") })
        #expect(outputs.contains { $0.contains("out of range") })
        #expect(outputs.contains { $0.contains("Item not found") })
    }

    @Test func reopenedEngineReplaysItemIDsSoReadItemWorksAcrossRestarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-reopen-items-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Zwei.sqlite")

        let email = GmailMessage(
            id: "msg-reopen",
            threadID: "thr-reopen",
            sender: "Bob <bob@example.com>",
            subject: "Specs",
            date: "Wed, 20 May 2026 11:00:00 +0200",
            body: "Full specification text with code word ALBATROSS."
        )
        let fake = FakeGmailClient(messages: [email])

        // Session 1: fetch email, then close engine and delete working state so session 2 rebuilds from Source.
        let source1 = try SourceStore.open(at: url, device: EngineHarness.device)
        let gemini1 = ScriptedProvider.gemini()
        gemini1.script(
            .toolCall("gmail_read_message", ["message_id": "msg-reopen"]),
            .text("Got Bob's specs email.")
        )
        let harness1 = try await EngineHarness.make(
            providers: [gemini1], source: source1, tools: GmailTools.tools(client: fake))
        _ = try await harness1.engine.send("Read Bob's specs")
        _ = try await harness1.settledReply(number: 1)
        let itemEntry = try #require(try source1.newest(10).first { $0.kind == .item })
        try await harness1.engine.close()
        try source1.setLocalValue(nil, for: "engine.workingState")
        source1.close()

        // Session 2: reopen from disk; rebuilt history includes the Item ID and read_item succeeds.
        let source2 = try SourceStore.open(at: url, device: EngineHarness.device)
        defer { source2.close() }
        let gemini2 = ScriptedProvider.gemini()
        gemini2.script(
            .toolCall("read_item", ["id": itemEntry.id.description, "page": "1"]),
            .text("The code word is ALBATROSS.")
        )
        let harness2 = try await EngineHarness.make(
            providers: [gemini2], source: source2, tools: GmailTools.tools(client: fake))
        _ = try await harness2.engine.send("What was the code word?")
        let reply2 = try await harness2.settledReply(number: 1)
        try await harness2.engine.close()

        #expect(reply2.text == "The code word is ALBATROSS.")
        let replayedTranscript = gemini2.requests.first?.transcript.map(\.text).joined(separator: "\n") ?? ""
        #expect(replayedTranscript.contains("Item ID: \(itemEntry.id)"))
        let readOutput = gemini2.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(readOutput.contains("ALBATROSS"))
    }
}
