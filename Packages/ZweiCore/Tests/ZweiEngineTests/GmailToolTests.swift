import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Gmail read-only tools through the chat engine: search, read message/thread, P2 taint, citations and approval preview.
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

    @Test func gmailToolsAreStrictlyReadOnlyAndP2() {
        let fake = FakeGmailClient()
        let tools = GmailTools.tools(client: fake)
        #expect(tools.map(\.name) == ["gmail_search", "gmail_read_message", "gmail_read_thread"])
        #expect(tools.allSatisfy { $0.outputTier == .p2 })
        #expect(GmailOAuth.readOnlyScope == "https://www.googleapis.com/auth/gmail.readonly")
    }

    @Test func searchingAndReadingEmailTaintsChatP2AndCitesSenderSubjectAndDate() async throws {
        let fake = FakeGmailClient(messages: [Self.rentEmail])
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("gmail_search", ["query": "landlord"]),
            .toolCall("gmail_read_message", ["message_id": "msg-rent"]),
            .text("Your landlord wrote that rent increases to 1,500 EUR from 1 June."),
            .text("Answered on-device."))
        let harness = try await EngineHarness.make(
            providers: [apple], tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("What did my landlord send last week?", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 1, in: chat.id)

        #expect(fake.searchQueries == ["landlord"])
        #expect(fake.readMessageIDs == ["msg-rent"])
        try await harness.waitFor(.chatTierRaised(chat.id, .p2))
        #expect(await harness.engine.chats().first?.tier == .p2)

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

        // Later P1 turn stays P2 and routes on-device.
        try await harness.engine.send("Thanks!", label: .p1, in: chat.id)
        let followUp = try await harness.settledReply(number: 2, in: chat.id)
        #expect(followUp.author == .appleOnDevice)
    }

    @Test func readingThreadCitesAllMessagesAndTaintsChatP2() async throws {
        let fake = FakeGmailClient(messages: [Self.dinner1, Self.dinner2])
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("gmail_read_thread", ["thread_id": "thr-dinner"]),
            .text("Alice and Bob agreed on 8pm Friday."))
        let harness = try await EngineHarness.make(
            providers: [apple], tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Summarise the dinner thread", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 1, in: chat.id)

        #expect(fake.readThreadIDs == ["thr-dinner"])
        #expect(await harness.engine.chats().first?.tier == .p2)
        #expect(reply.citations == [Self.dinner1.citation, Self.dinner2.citation])
    }

    @Test func gmailReadMidCallOnOpenRouterWithholdsResultAndReroutesAtP2() async throws {
        let fake = FakeGmailClient(messages: [Self.rentEmail])
        let apple = ScriptedProvider.apple()
        apple.script(.text("Answered privately on-device."))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(
            .toolCall("gmail_read_message", ["message_id": "msg-rent"]),
            .text("Must never reach OpenRouter."))
        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet]),
            tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Read my rent email", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(fake.readMessageIDs == ["msg-rent"])
        #expect(openRouter.requests.count == 1)
        #expect(!openRouter.requests.contains { $0.toolResults.contains { $0.contains("1,500 EUR") } })
        #expect(reply.author == .appleOnDevice)
        #expect(await harness.engine.chats().first?.tier == .p2)
    }

    @Test func approvalCardAfterGmailReadShowsEmailToolResult() async throws {
        let fake = FakeGmailClient(messages: [Self.rentEmail])
        let apple = ScriptedProvider.apple()
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple],
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet]),
            tools: GmailTools.tools(client: fake))
        let chat = try await harness.engine.newChat()

        // Turn 1: reads email, taints chat P2.
        apple.script(
            .toolCall("gmail_read_message", ["message_id": "msg-rent"]),
            .text("Rent goes up to 1,500 EUR."))
        try await harness.engine.send("Check my rent email", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        // Turn 2: on-device overflows & PCC fails -> OpenRouter approval card must show the Gmail result.
        apple.script(.failure("The input exceeds the context window: 9000 tokens, limit 8192"), .failure("PCC unavailable"))
        try await harness.engine.send("Draft a polite reply", label: .p1, in: chat.id)
        let approval = try await harness.approvalRequest(number: 1, in: chat.id)

        #expect(approval.transcript.contains {
            $0.role == .tool(name: "gmail_read_message")
                && $0.text.contains("Landlord <landlord@example.com>")
                && $0.text.contains("1,500 EUR")
        })
        try await harness.engine.deny(approval.id)
        _ = try await harness.settledReply(number: 2, in: chat.id)
    }
}
