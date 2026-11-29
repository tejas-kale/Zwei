import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

/// Tool taint: each tool declares the tier of what it returns, and a result raises the chat to that tier at once.
@Suite struct ToolTaintTests {
    static let sonnet = OpenRouterTests.sonnet

    /// A fake tool that counts its calls.
    final class FakeTool: Sendable {
        final class Log: Sendable {
            let calls = Mutex<[[String: String]]>([])
        }

        private let log = Log()
        let tool: ChatTool

        init(name: String, tier: Tier, output: String) {
            let log = log
            tool = ChatTool(
                name: name, description: "A fake \(name)", parameters: ["query": "What to look for"], outputTier: tier
            ) { arguments in
                log.calls.withLock { $0.append(arguments) }
                return output
            }
        }

        var calls: [[String: String]] { log.calls.withLock { $0 } }
    }

    @Test func aP2ToolResultTaintsAP1ChatForGood() async throws {
        let gmail = FakeTool(name: "read_email", tier: .p2, output: "From: landlord. Rent goes up in May.")
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("read_email", ["query": "landlord"]), .text("Your rent goes up in May."),
            .text("On-device now."))
        let store = InMemoryChatStore()
        let harness = try await EngineHarness.make(providers: [apple], store: store, tools: [gmail.tool])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("What did my landlord send?", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(number: 1, in: chat.id)

        #expect(reply.text == "Your rent goes up in May.")
        #expect(gmail.calls == [["query": "landlord"]])
        try await harness.waitFor(.toolCalled(chat: chat.id, name: "read_email", tier: .p2))
        try await harness.waitFor(.chatTierRaised(chat.id, .p2))
        #expect(await harness.engine.chats().first?.tier == .p2)
        #expect(try await store.loadChats().first?.summary.tier == .p2)

        try await harness.engine.send("Thanks", label: .p1, in: chat.id)
        #expect(try await harness.settledReply(number: 2, in: chat.id).author == .appleOnDevice)
    }

    @Test func aLowerTierToolResultNeverLowersTheChat() async throws {
        let posts = FakeTool(name: "search_posts", tier: .p0, output: "Public posts about Swift.")
        let apple = ScriptedProvider.apple()
        apple.script(.toolCall("search_posts", ["query": "swift"]), .text("People like Swift."))
        let harness = try await EngineHarness.make(providers: [apple], tools: [posts.tool])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis, and what do people say about Swift?", label: .p2, in: chat.id)
        _ = try await harness.settledReply(in: chat.id)

        #expect(posts.calls.count == 1)
        #expect(await harness.engine.chats().first?.tier == .p2)
    }

    /// A P1 chat on OpenRouter reads email mid-reply: the tainted follow-up request is never sent to OpenRouter;
    /// the reply moves to P2 routing instead.
    @Test func aP2ToolResultMidCallNeverReachesOpenRouter() async throws {
        let gmail = FakeTool(name: "read_email", tier: .p2, output: "From: landlord. Rent goes up in May.")
        let apple = ScriptedProvider.apple()
        apple.script(.text("On-device answer."))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.toolCall("read_email", ["query": "landlord"]), .text("Must never be asked."))
        let harness = try await EngineHarness.make(
            providers: [apple], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]), tools: [gmail.tool])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("What did my landlord send?", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(gmail.calls.count == 1)
        #expect(openRouter.requests.count == 1)
        #expect(!openRouter.requests.contains { $0.transcript.contains { $0.text.contains("Rent goes up") } })
        #expect(reply.status == .complete)
        #expect(reply.text == "On-device answer.")
        #expect(reply.author == .appleOnDevice)
        #expect(await harness.engine.chats().first?.tier == .p2)
    }

    /// Even when the user approved an OpenRouter call for a P2 chat, a newly fetched P2 tool result was not in the
    /// approval card and must be withheld so it is never sent to OpenRouter under the prior approval.
    @Test func anApprovedOpenRouterCallNeverReceivesNewlyFetchedP2ToolResults() async throws {
        let gmail = FakeTool(name: "read_email", tier: .p2, output: "From: landlord. Rent goes up in May.")
        let apple = ScriptedProvider.apple()
        apple.script(.failure("Prompt exceeds the context window"))
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.toolCall("read_email", ["query": "landlord"]), .text("Must never be asked."))
        let harness = try await EngineHarness.make(
            providers: [apple], routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter, models: [Self.sonnet]), tools: [gmail.tool])
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("My diagnosis, and check what my landlord sent.", label: .p2, in: chat.id)
        let approval = try await harness.approvalRequest(in: chat.id)
        try await harness.engine.approve(approval.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(gmail.calls.count == 1)
        #expect(openRouter.requests.count == 1)
        #expect(!openRouter.requests.contains { $0.transcript.contains { $0.text.contains("Rent goes up") } })
        #expect(reply.status != .complete)
    }
}
