import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

private final class FakeLocalModelRunner: LocalModelRunner, Sendable {
    private let state = Mutex<([[LocalChatTurn]], [String])>(([], ["Hello ", "from ", "Gemma 4!"]))

    var recordedTranscripts: [[LocalChatTurn]] { state.withLock { $0.0 } }

    func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error> {
        let chunks = state.withLock { pair -> [String] in
            pair.0.append(messages)
            return pair.1
        }
        return AsyncThrowingStream { continuation in
            for chunk in chunks {
                continuation.yield(.delta(chunk))
            }
            continuation.yield(.completed(tokensIn: 14, tokensOut: 6))
            continuation.finish()
        }
    }
}

@Suite struct LocalGemmaTests {
    @Test func p2PrefersLocalGemmaBeforeAppleOnDevice() {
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

    @Test func engineStreamsReplyAndRecordsZeroRetentionAuditForLocalGemma() async throws {
        let runner = FakeLocalModelRunner()
        let audit = InMemoryAuditLog()
        let apple = ScriptedProvider.apple()
        let config = ChatEngine.Configuration(
            store: InMemoryChatStore(),
            workingState: .inMemory,
            providers: .scripted([apple]),
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            localRunner: runner,
            localGemmaModel: .gemma4E4B,
            auditLog: audit
        )
        let engine = try await ChatEngine.open(config)
        let chat = try await engine.newChat()
        try await engine.send("Keep this private", label: .p2, in: chat.id)

        let settled: ChatMessage = try await eventually(.seconds(5)) {
            let messages = try await engine.messages(in: chat.id)
            guard let last = messages.last, last.role == .assistant, last.status == .complete else { return nil }
            return last
        }

        #expect(settled.text == "Hello from Gemma 4!")
        #expect(settled.author == .gemma4E4B)
        #expect(runner.recordedTranscripts.count == 1)
        #expect(runner.recordedTranscripts[0].last?.text == "Keep this private")

        let records = await audit.records()
        #expect(records.count == 1)
        #expect(records[0].model == .gemma4E4B)
        #expect(records[0].zeroRetention == true)
        #expect(records[0].tokensIn == 14)
        #expect(records[0].tokensOut == 6)
        #expect(records[0].succeeded == true)
        try await engine.close()
    }
}
