import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Gmail read-only tools through the chat engine: search, read message/thread and citations.
@Suite struct GmailToolTests {
    static let rentEmail = GmailMessage(
        id: "msg-rent",
        threadID: "thr-rent",
        sender: "Landlord <landlord@example.com>",
        recipients: ["Me <me@example.com>"],
        subject: "June rent increase",
        date: "Mon, 12 May 2026 09:00:00 +0200",
        snippet: "Your rent will increase to 1,500 EUR from 1 June.",
        body: "Hello,\nYour rent will increase to 1,500 EUR from 1 June.\nRegards,\nLandlord")

    static let dinner1 = GmailMessage(
        id: "msg-d1",
        threadID: "thr-dinner",
        sender: "Alice <alice@example.com>",
        subject: "Friday dinner",
        date: "Wed, 14 May 2026 12:00:00 +0200",
        body: "Shall we meet at 8pm on Friday?")

    static let dinner2 = GmailMessage(
        id: "msg-d2",
        threadID: "thr-dinner",
        sender: "Bob <bob@example.com>",
        subject: "Re: Friday dinner",
        date: "Wed, 14 May 2026 12:30:00 +0200",
        body: "Yes, 8pm works for me!")

    @Test func gmailToolsAreStrictlyReadOnly() {
        let fake = FakeGmailClient()
        let tools = GmailTools.tools(client: fake)
        #expect(tools.map(\.name) == ["gmail_search", "gmail_read_message", "gmail_read_thread"])
        #expect(GmailOAuth.readOnlyScope == "https://www.googleapis.com/auth/gmail.readonly")
    }

    @Test func searchingAndReadingEmailCitesSenderSubjectAndDate() async throws {
        let fake = FakeGmailClient(messages: [Self.rentEmail])
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("gmail_search", ["query": "landlord"]),
            .toolCall("gmail_read_message", ["message_id": "msg-rent"]),
            .text("Your landlord wrote that rent increases to 1,500 EUR from 1 June."),
            .text("You are welcome."))
        let harness = try await EngineHarness.make(
            providers: [apple], tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("What did my landlord send last week?", in: chat.id)
        let reply = try await harness.settledReply(number: 1, in: chat.id)

        #expect(fake.searchQueries == ["landlord"])
        #expect(fake.readMessageIDs == ["msg-rent"])

        // Citations list sender, subject and date of the email used.
        #expect(reply.citations == [Self.rentEmail.citation])
        #expect(reply.citations.first?.sender == "Landlord <landlord@example.com>")
        #expect(reply.citations.first?.subject == "June rent increase")
        #expect(reply.citations.first?.date == "Mon, 12 May 2026 09:00:00 +0200")

        // Tool outputs also carry structured sender, subject and date metadata for the model.
        #expect(reply.toolResults.contains {
            $0.toolName == "gmail_read_message"
                && $0.text.contains("Landlord <landlord@example.com>")
                && $0.text.contains("June rent increase")
                && $0.text.contains("Mon, 12 May 2026 09:00:00 +0200")
        })

        // The chat carries on after the tool turn.
        try await harness.engine.send("Thanks!", in: chat.id)
        let followUp = try await harness.settledReply(number: 2, in: chat.id)
        #expect(followUp.text == "You are welcome.")
    }

    @Test func readingThreadCitesAllMessages() async throws {
        let fake = FakeGmailClient(messages: [Self.dinner1, Self.dinner2])
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("gmail_read_thread", ["thread_id": "thr-dinner"]),
            .text("Alice and Bob agreed on 8pm Friday."))
        let harness = try await EngineHarness.make(
            providers: [apple], tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Summarise the dinner thread", in: chat.id)
        let reply = try await harness.settledReply(number: 1, in: chat.id)

        #expect(fake.readThreadIDs == ["thr-dinner"])
        #expect(reply.citations == [Self.dinner1.citation, Self.dinner2.citation])
    }

}
