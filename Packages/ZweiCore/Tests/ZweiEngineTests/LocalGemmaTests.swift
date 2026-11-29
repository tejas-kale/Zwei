import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

private final class FakeLocalModelRunner: LocalModelRunner, Sendable {
    private let state: Mutex<([[LocalChatTurn]], [[LocalToolSpec]], [[LocalStreamEvent]])>

    init(rounds: [[LocalStreamEvent]] = [[.delta("Hello "), .delta("from "), .delta("Gemma 4!"), .completed(tokensIn: 14, tokensOut: 6)]]) {
        state = Mutex(([], [], rounds))
    }

    var recordedTranscripts: [[LocalChatTurn]] { state.withLock { $0.0 } }
    var recordedTools: [[LocalToolSpec]] { state.withLock { $0.1 } }

    func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn],
        tools: [LocalToolSpec]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error> {
        let events = state.withLock { tuple -> [LocalStreamEvent] in
            tuple.0.append(messages)
            tuple.1.append(tools)
            return tuple.2.isEmpty ? [] : tuple.2.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}

private final class HangingLocalModelRunner: LocalModelRunner, Sendable {
    let terminated = Mutex(false)

    func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn],
        tools: [LocalToolSpec]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error> {
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { _ in
                self.terminated.withLock { $0 = true }
            }
        }
    }
}

@Suite struct LocalGemmaTests {
    @Test func p2PrefersLocalGemmaBeforeAppleOnDeviceByDefault() {
        let availability = Router.Availability(
            privateCloudCompute: false,
            localGemmaModel: .gemma4E4B,
            openRouterModels: ["openai/gpt-5"]
        )
        let first = Router.next(Router.Request(tier: .p2, availability: availability))
        #expect(first == .call(.gemma4E4B))

        let afterGemmaFails = Router.next(
            Router.Request(
                tier: .p2,
                failures: [Router.Failure(model: .gemma4E4B, reason: .error)],
                availability: availability
            )
        )
        #expect(afterGemmaFails == .call(.appleOnDevice))
    }

    @Test func p2RespectsCustomUserConfiguredModelOrder() {
        let availability = Router.Availability(
            privateCloudCompute: false,
            localGemmaModel: .gemma4E4B,
            macModel: "qwen2.5-14b",
            openRouterModels: ["openai/gpt-5"],
            p2Order: [.macLMStudio, .localGemma, .appleOnDevice, .applePCC, .openRouter]
        )
        let first = Router.next(Router.Request(tier: .p2, availability: availability))
        #expect(first == .call(.lmStudio("qwen2.5-14b")))

        let second = Router.next(
            Router.Request(
                tier: .p2,
                failures: [Router.Failure(model: .lmStudio("qwen2.5-14b"), reason: .error)],
                availability: availability
            )
        )
        #expect(second == .call(.gemma4E4B))
    }

    @Test func p1CanExplicitlyPickLocalGemma() {
        let availability = Router.Availability(
            privateCloudCompute: false,
            localGemmaModel: .gemma4E2B,
            openRouterModels: ["openai/gpt-5"]
        )
        let route = Router.next(
            Router.Request(tier: .p1, availability: availability, preferredModel: .gemma4E2B)
        )
        #expect(route == .call(.gemma4E2B))
    }

    @Test func engineStreamsReplyAndCallsToolsWithLocalGemma() async throws {
        let runner = FakeLocalModelRunner(rounds: [
            [
                .toolCall(name: "x_search_posts", arguments: ["query": "from:jeremyphoward"]),
                .completed(tokensIn: 20, tokensOut: 10),
            ],
            [
                .delta("Jeremy posted about Solveit."),
                .completed(tokensIn: 40, tokensOut: 8),
            ],
        ])
        let xTool = ChatTool(
            name: "x_search_posts",
            description: "Search recent X posts",
            parameters: ["query": "Search query"],
            outputTier: .p0
        ) { args in
            "Post by @jeremyphoward: Working on Solveit today! (query=\(args["query"] ?? ""))"
        }
        let audit = InMemoryAuditLog()
        let apple = ScriptedProvider.apple()
        let config = ChatEngine.Configuration(
            store: InMemoryChatStore(),
            workingState: .inMemory,
            providers: .scripted([apple]),
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            localRunner: runner,
            localGemmaModel: .gemma4E4B,
            auditLog: audit,
            tools: [xTool]
        )
        let engine = try await ChatEngine.open(config)
        let chat = try await engine.newChat()
        try await engine.send("Latest tweets by Jeremy Howard?", label: .p2, in: chat.id)

        let settled: ChatMessage = try await eventually(.seconds(5)) {
            let messages = try await engine.messages(in: chat.id)
            guard let last = messages.last, last.role == .assistant, last.status == .complete else { return nil }
            return last
        }

        #expect(settled.text == "Jeremy posted about Solveit.")
        #expect(settled.author == .gemma4E4B)
        #expect(runner.recordedTools.first?.map(\.name) == ["x_search_posts"])
        #expect(runner.recordedTranscripts.count == 2)
        #expect(runner.recordedTranscripts[1].last?.text.contains("Solveit") == true)

        let records = await audit.records()
        #expect(records.count == 1)
        #expect(records[0].model == .gemma4E4B)
        #expect(records[0].zeroRetention == true)
        #expect(records[0].tokensIn == 60)
        #expect(records[0].tokensOut == 18)
        #expect(records[0].succeeded == true)
        try await engine.close()
    }

    @Test func forkToMacArchivesOriginalChatAndSendsLastPromptToMac() async throws {
        let store = InMemoryChatStore()
        let runner = FakeLocalModelRunner()
        let fakeMac = ScriptedLMStudio(models: ["bionic-model"])
        fakeMac.script(.text("Stronger Mac answer."))
        let apple = ScriptedProvider.apple()
        let config = ChatEngine.Configuration(
            store: store,
            workingState: .inMemory,
            providers: .scripted([apple]),
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            lmStudio: .scripted(fakeMac, model: "bionic-model"),
            localRunner: runner,
            localGemmaModel: .gemma4E2B
        )
        let engine = try await ChatEngine.open(config)
        let chat = try await engine.newChat()
        try await engine.send("Explain transformers simply", label: .p2, in: chat.id)

        let inbuiltReply: ChatMessage = try await eventually(.seconds(5)) {
            let messages = try await engine.messages(in: chat.id)
            guard let last = messages.last, last.role == .assistant, last.status == .complete else { return nil }
            return last
        }
        #expect(inbuiltReply.author == .gemma4E2B)

        let forked = try await engine.forkToMac(in: chat.id)
        #expect(forked.id != chat.id)
        // Sidebar only shows the forked chat, not the archived original.
        #expect(await engine.chats().map(\.id) == [forked.id])

        let macReply: ChatMessage = try await eventually(.seconds(5)) {
            let messages = try await engine.messages(in: forked.id)
            guard let last = messages.last, last.role == .assistant, last.status == .complete else { return nil }
            return last
        }
        #expect(macReply.text == "Stronger Mac answer.")
        #expect(macReply.author == .lmStudio("bionic-model"))

        // Original conversation (with inbuilt model's answer) is still preserved on record in storage.
        let storedAll = await store.loadChats()
        let archivedOriginal = storedAll.first { $0.summary.id == chat.id }
        #expect(archivedOriginal?.summary.isArchived == true)
        #expect(archivedOriginal?.messages.last?.text == "Hello from Gemma 4!")

        try await engine.close()
    }

    @Test func stopCancelsStalledLocalGemmaReplyPromptly() async throws {
        let runner = HangingLocalModelRunner()
        let apple = ScriptedProvider.apple()
        let config = ChatEngine.Configuration(
            store: InMemoryChatStore(),
            workingState: .inMemory,
            providers: .scripted([apple]),
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            callTimeout: CallTimeout(idle: .seconds(30), total: .seconds(60)),
            localRunner: runner,
            localGemmaModel: .gemma4E4B
        )
        let engine = try await ChatEngine.open(config)
        let chat = try await engine.newChat()
        try await engine.send("Show me the latest 3 tweets by Jeremy Howard.", label: .p2, in: chat.id)

        // Wait until the streaming placeholder is in place.
        let _: Bool = try await eventually(.seconds(2)) {
            let messages = try await engine.messages(in: chat.id)
            return messages.last?.status == .streaming ? true : nil
        }

        let stopFinished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                try? await engine.stop(in: chat.id)
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        #expect(stopFinished, "stop(in:) hung while local Gemma stream was stalled")
        #expect(runner.terminated.withLock { $0 }, "local runner stream was never cancelled")
        let messages = try await engine.messages(in: chat.id)
        #expect(messages.last?.status == MessageStatus.stopped)
        if stopFinished {
            try await engine.close()
        }
    }

    @Test func stalledLocalGemmaTimesOutAndFallsBack() async throws {
        let runner = HangingLocalModelRunner()
        let apple = ScriptedProvider.apple()
        apple.script(.text("Fallback from Apple on-device."))
        let config = ChatEngine.Configuration(
            store: InMemoryChatStore(),
            workingState: .inMemory,
            providers: .scripted([apple]),
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            callTimeout: CallTimeout(idle: .milliseconds(250), total: .seconds(2)),
            localRunner: runner,
            localGemmaModel: .gemma4E4B
        )
        let engine = try await ChatEngine.open(config)
        let chat = try await engine.newChat()
        try await engine.send("Show me the latest 3 tweets by Jeremy Howard.", label: .p2, in: chat.id)

        let settled: ChatMessage = try await eventually(.seconds(2)) {
            let messages = try await engine.messages(in: chat.id)
            guard let last = messages.last, last.role == .assistant, last.status != .streaming else { return nil }
            return last
        }

        #expect(runner.terminated.withLock { $0 }, "stalled local runner stream was never cancelled on timeout")
        #expect(settled.status == .complete)
        #expect(settled.author == .appleOnDevice)
        #expect(settled.text == "Fallback from Apple on-device.")
        try await engine.close()
    }
}
