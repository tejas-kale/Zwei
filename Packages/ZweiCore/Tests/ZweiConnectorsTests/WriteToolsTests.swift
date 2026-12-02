import Foundation
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct WriteToolsTests {
    @Test func everyWriteToolIsNewAndCarriesWriteSpec() {
        let registry = WriteToolRegistry(
            gmail: FakeGmailWriteClient(),
            calendar: FakeCalendarWriteClient(),
            github: FakeGitHubWriteClient(),
            x: FakeXWriteClient()
        )
        let writeTools = registry.tools()
        #expect(!writeTools.isEmpty)
        #expect(writeTools.allSatisfy { $0.isWrite })

        let readNames = Set(
            GmailTools.tools(client: FakeGmailClient()).map(\.name)
                + CalendarTools.tools(client: FakeCalendarClient()).map(\.name)
                + GitHubTools.make(client: LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore())).map(\.name)
                + XTools.make(client: LiveXClient(oauthProvider: { nil })).map(\.name)
        )
        let writeNames = Set(writeTools.map(\.name))
        #expect(readNames.isDisjoint(with: writeNames))
    }

    @Test func sentMailCannotSmuggleHeadersAndEncodesANonASCIISubject() {
        let mime = HTTPGmailClient.mimeMessage(
            to: "anna@example.com\r\nBcc: eve@example.com", subject: "Grüße\nBcc: eve@example.com", body: "Hi Anna")
        let headerBlock = mime.components(separatedBy: "\r\n\r\n")[0]
        #expect(!headerBlock.contains("\nBcc:"))
        #expect(headerBlock.contains("Subject: =?UTF-8?B?"))
        #expect(mime.hasSuffix("\r\n\r\nHi Anna"))
    }

    @Test func undoGeneratedForReversibleWritesAndNeverForSentMailOrPublicPosts() async throws {
        let gmail = FakeGmailWriteClient(labelsByMessage: ["m1": ["INBOX", "UNREAD"]])
        let calendar = FakeCalendarWriteClient(events: [
            CalendarEvent(
                id: "e1", summary: "Standup", start: "2026-12-03T09:00:00Z", end: "2026-12-03T09:30:00Z")
        ])
        let github = FakeGitHubWriteClient(issues: [
            GitHubIssue(
                number: 10, title: "Bug", state: "open", author: "alice", repository: "me/repo",
                labels: ["triage"], htmlURL: URL(string: "https://github.com/me/repo/issues/10")!)
        ])
        let x = FakeXWriteClient()
        let registry = WriteToolRegistry(gmail: gmail, calendar: calendar, github: github, x: x)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        // Archive email -> reversible with Undo
        let archiveResult = await registry.execute(
            WriteOperation(
                service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
                arguments: ["message_id": "m1"], summary: "Archive m1"),
            now: now
        )
        #expect(archiveResult.succeeded)
        #expect(!gmail.labels(for: "m1").contains("INBOX"))
        let archiveUndo = try #require(archiveResult.undo)
        try await registry.executeUndo(archiveUndo)
        #expect(gmail.labels(for: "m1").contains("INBOX"))

        // Calendar move -> reversible with Undo
        let moveResult = await registry.execute(
            WriteOperation(
                service: .calendar, kind: .calendarMoveEvent, toolName: "calendar_move_event",
                arguments: [
                    "event_id": "e1", "calendar_id": "primary",
                    "start": "2026-12-03T11:00:00Z", "end": "2026-12-03T11:30:00Z",
                ],
                summary: "Move Standup"),
            now: now
        )
        #expect(moveResult.succeeded)
        #expect(calendar.event(id: "e1")?.start == "2026-12-03T11:00:00Z")
        let moveUndo = try #require(moveResult.undo)
        try await registry.executeUndo(moveUndo)
        #expect(calendar.event(id: "e1")?.start == "2026-12-03T09:00:00Z")

        // Send email -> NEVER undoable
        let sendResult = await registry.execute(
            WriteOperation(
                service: .gmail, kind: .gmailSend, toolName: "gmail_send_email",
                arguments: ["to": "anna@example.com", "subject": "Hi", "body": "Hello"],
                summary: "Send email"),
            now: now
        )
        #expect(sendResult.succeeded)
        #expect(sendResult.undo == nil)
        #expect(sendResult.url != nil)

        // Public X post -> NEVER undoable
        let postResult = await registry.execute(
            WriteOperation(
                service: .x, kind: .xPost, toolName: "x_create_post",
                arguments: ["text": "Hello world"], summary: "Post on X"),
            now: now
        )
        #expect(postResult.succeeded)
        #expect(postResult.undo == nil)
        #expect(postResult.url != nil)

        // GitHub comment -> NEVER undoable
        let commentResult = await registry.execute(
            WriteOperation(
                service: .github, kind: .githubAddComment, toolName: "github_add_comment",
                arguments: ["repo": "me/repo", "number": "10", "body": "On it"], summary: "Comment"),
            now: now
        )
        #expect(commentResult.succeeded)
        #expect(commentResult.undo == nil)
        #expect(commentResult.url != nil)
    }
}
