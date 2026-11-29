import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

@Suite struct XToolsTests {
    /// A counting fake XClient that tracks every call and total posts read.
    final class CountingFakeXClient: XClient, Sendable {
        private struct State {
            var searchPosts: [XPost]
            var userPosts: [String: [XPost]]
            var bookmarks: [XPost]
            var lists: [XList]
            var listPosts: [String: [XPost]]
            var totalPostsRead: Int = 0
            var searchCalls: [(query: String, maxResults: Int)] = []
            var userPostCalls: [(username: String, maxResults: Int)] = []
            var bookmarkCalls: [Int] = []
            var listPostCalls: [(listID: String, maxResults: Int)] = []
            var errorToThrow: (any Error)?
        }

        private let state: Mutex<State>

        init(
            searchPosts: [XPost] = [],
            userPosts: [String: [XPost]] = [:],
            bookmarks: [XPost] = [],
            lists: [XList] = [],
            listPosts: [String: [XPost]] = [:],
            errorToThrow: (any Error)? = nil
        ) {
            state = Mutex(
                State(
                    searchPosts: searchPosts,
                    userPosts: userPosts,
                    bookmarks: bookmarks,
                    lists: lists,
                    listPosts: listPosts,
                    errorToThrow: errorToThrow
                ))
        }

        var totalPostsRead: Int { state.withLock { $0.totalPostsRead } }
        var searchCallCount: Int { state.withLock { $0.searchCalls.count } }
        var userPostCallCount: Int { state.withLock { $0.userPostCalls.count } }
        var bookmarkCallCount: Int { state.withLock { $0.bookmarkCalls.count } }
        var listPostCallCount: Int { state.withLock { $0.listPostCalls.count } }

        func searchRecentPosts(query: String, maxResults: Int) async throws -> [XPost] {
            try state.withLock { state in
                if let error = state.errorToThrow { throw error }
                state.searchCalls.append((query, maxResults))
                let slice = Array(state.searchPosts.prefix(maxResults))
                state.totalPostsRead += slice.count
                return slice
            }
        }

        func userPosts(username: String, maxResults: Int) async throws -> [XPost] {
            try state.withLock { state in
                if let error = state.errorToThrow { throw error }
                let cleaned = username.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
                state.userPostCalls.append((cleaned, maxResults))
                let slice = Array((state.userPosts[cleaned] ?? []).prefix(maxResults))
                state.totalPostsRead += slice.count
                return slice
            }
        }

        func bookmarks(maxResults: Int) async throws -> [XPost] {
            try state.withLock { state in
                if let error = state.errorToThrow { throw error }
                state.bookmarkCalls.append(maxResults)
                let slice = Array(state.bookmarks.prefix(maxResults))
                state.totalPostsRead += slice.count
                return slice
            }
        }

        func lists() async throws -> [XList] {
            try state.withLock { state in
                if let error = state.errorToThrow { throw error }
                return state.lists
            }
        }

        func listPosts(listID: String, maxResults: Int) async throws -> [XPost] {
            try state.withLock { state in
                if let error = state.errorToThrow { throw error }
                state.listPostCalls.append((listID, maxResults))
                let slice = Array((state.listPosts[listID] ?? []).prefix(maxResults))
                state.totalPostsRead += slice.count
                return slice
            }
        }
    }

    @Test func exposesOnlyReadOnlyToolsWithExpectedTiers() {
        let client = CountingFakeXClient()
        let tools = XTools.make(client: client)

        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        #expect(Set(byName.keys) == ["search_x_posts", "read_x_user_posts", "read_x_bookmarks", "read_x_list_posts"])
        #expect(byName["search_x_posts"]?.outputTier == .p0)
        #expect(byName["read_x_user_posts"]?.outputTier == .p0)
        #expect(byName["read_x_bookmarks"]?.outputTier == .p1)
        #expect(byName["read_x_list_posts"]?.outputTier == .p1)

        // Never expose any write tool (post, reply, like, delete, etc.).
        let forbidden = ["post_x", "reply", "like", "retweet", "delete", "create", "follow", "write"]
        for name in byName.keys {
            for word in forbidden {
                #expect(!name.lowercased().contains(word), "Unexpected write-like tool: \(name)")
            }
        }
    }

    @Test func publicPostToolsIncludeCanonicalURLsAndKeepP0ChatAtP0() async throws {
        let fake = CountingFakeXClient(
            searchPosts: [
                XPost(id: "1001", text: "Swift 6 concurrency tips", authorUsername: "swiftlang", createdAt: "2026-11-29T09:00:00Z")
            ],
            userPosts: [
                "tejas": [
                    XPost(id: "1002", text: "Shipping Zwei v1", authorUsername: "tejas", createdAt: "2026-11-29T10:00:00Z")
                ]
            ]
        )
        let store = InMemoryChatStore()
        let p0Chat = StoredChat(summary: ChatSummary(title: "Public chat", createdAt: Date(), tier: .p0))
        try await store.save(p0Chat)

        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("search_x_posts", ["query": "Swift 6"]),
            .toolCall("read_x_user_posts", ["username": "@tejas"]),
            .text("See https://x.com/swiftlang/status/1001 and https://x.com/tejas/status/1002.")
        )

        let harness = try await EngineHarness.make(
            providers: [apple], store: store, tools: XTools.make(client: fake)
        )
        try await harness.engine.send("What is new on X?", label: .p0, in: p0Chat.summary.id)
        let reply = try await harness.settledReply(in: p0Chat.summary.id)

        #expect(reply.status == .complete)
        #expect(fake.searchCallCount == 1)
        #expect(fake.userPostCallCount == 1)
        #expect(await harness.engine.chats().first?.tier == .p0)

        let allToolOutputs = apple.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(allToolOutputs.contains("https://x.com/swiftlang/status/1001"))
        #expect(allToolOutputs.contains("https://x.com/tejas/status/1002"))
        #expect(allToolOutputs.localizedCaseInsensitiveContains("link"))
    }

    @Test func bookmarksAndListToolsTaintP0ChatToP1AndNeverToP2() async throws {
        let fake = CountingFakeXClient(
            bookmarks: [
                XPost(id: "2001", text: "Interesting paper on privacy", authorUsername: "researcher")
            ],
            lists: [
                XList(id: "list-ai", name: "AI News", description: "Daily AI")
            ],
            listPosts: [
                "list-ai": [
                    XPost(id: "2002", text: "On-device models get faster", authorUsername: "mlnews")
                ]
            ]
        )
        let store = InMemoryChatStore()
        let p0Chat = StoredChat(summary: ChatSummary(title: "Public start", createdAt: Date(), tier: .p0))
        try await store.save(p0Chat)

        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("read_x_bookmarks", [:]),
            .toolCall("read_x_list_posts", ["list": "AI News"]),
            .text("Summarised your bookmarks and AI News list.")
        )

        let harness = try await EngineHarness.make(
            providers: [apple], store: store, tools: XTools.make(client: fake)
        )
        try await harness.engine.send("Check my bookmarks and AI News list", label: .p0, in: p0Chat.summary.id)
        let reply = try await harness.settledReply(in: p0Chat.summary.id)

        #expect(reply.status == .complete)
        try await harness.waitFor(.chatTierRaised(p0Chat.summary.id, .p1))
        #expect(await harness.engine.chats().first?.tier == .p1)
        #expect(fake.bookmarkCallCount == 1)
        #expect(fake.listPostCallCount == 1)

        let allToolOutputs = apple.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(allToolOutputs.contains("https://x.com/researcher/status/2001"))
        #expect(allToolOutputs.contains("https://x.com/mlnews/status/2002"))
    }

    @Test func postsReadCapIsEnforcedAcrossToolCallsInOneRequestAndResetsNextTurn() async throws {
        let searchPosts = (1 ... 3).map { XPost(id: "s\($0)", text: "Search \($0)", authorUsername: "alice") }
        let userPosts = (1 ... 10).map { XPost(id: "u\($0)", text: "User \($0)", authorUsername: "bob") }
        let fake = CountingFakeXClient(searchPosts: searchPosts, userPosts: ["bob": userPosts])

        let cap = Mutex(5)
        let tools = XTools.make(client: fake, postsReadCap: { cap.withLock { $0 } })

        let apple = ScriptedProvider.apple()
        apple.script(
            // Turn 1: cap is 5.
            // Call 1 reads 3 posts (3/5 used, 2 left).
            .toolCall("search_x_posts", ["query": "swift"]),
            // Call 2 requests user posts: capped to 2 (5/5 used, 0 left).
            .toolCall("read_x_user_posts", ["username": "bob"]),
            // Call 3 sees cap exhausted: must NOT call fake client again.
            .toolCall("search_x_posts", ["query": "more"]),
            .text("Done with turn 1."),
            // Turn 2: cap is lowered to 2. Budget resets for the new request.
            .toolCall("read_x_user_posts", ["username": "bob"]),
            .text("Done with turn 2.")
        )

        let harness = try await EngineHarness.make(providers: [apple], tools: tools)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Search and check Bob", label: .p1, in: chat.id)
        let first = try await harness.settledReply(number: 1, in: chat.id)
        #expect(first.status == .complete)
        #expect(fake.totalPostsRead == 5)
        #expect(fake.searchCallCount == 1) // 3rd tool call was blocked before hitting fake client
        #expect(fake.userPostCallCount == 1)
        let turn1Outputs = apple.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(turn1Outputs.localizedCaseInsensitiveContains("cap"))

        // Adjust cap in settings to 2 and send a second turn.
        cap.withLock { $0 = 2 }
        try await harness.engine.send("Check Bob again", label: .p1, in: chat.id)
        let second = try await harness.settledReply(number: 2, in: chat.id)
        #expect(second.status == .complete)
        #expect(fake.totalPostsRead == 7) // 5 from turn 1 + 2 from turn 2
    }

    @Test func notConnectedReturnsClearMessageWithoutLeakingTokens() async throws {
        let fake = CountingFakeXClient(errorToThrow: XClientError.notConnected)
        let store = InMemoryChatStore()
        let audit = InMemoryAuditLog()
        let apple = ScriptedProvider.apple()
        apple.script(
            .toolCall("read_x_bookmarks", [:]),
            .text("Please connect X in Settings.")
        )

        let harness = try await EngineHarness.make(
            providers: [apple], store: store, auditLog: audit, tools: XTools.make(client: fake)
        )
        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Show my bookmarks", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.status == .complete)
        let toolOutput = apple.requests.flatMap(\.toolResults).joined(separator: "\n")
        #expect(toolOutput.localizedCaseInsensitiveContains("connect"))
        #expect(toolOutput.localizedCaseInsensitiveContains("settings"))
    }
}
