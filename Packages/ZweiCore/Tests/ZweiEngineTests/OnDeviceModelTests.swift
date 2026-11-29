#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Testing
    import ZweiDomain
    import ZweiEngine

    /// Whether Apple's on-device model can answer here (Apple Intelligence on, model downloaded).
    let onDeviceModelAvailable = SystemLanguageModel.default.isAvailable

    /// The real path: the engine on the kit's Foundation Models provider. Skipped where the model is unavailable.
    @Suite(.enabled(if: onDeviceModelAvailable, "Needs Apple's on-device model"))
    struct OnDeviceModelTests {
        @Test func theOnDeviceModelAnswersAndIsNamed() async throws {
            let engine = try await ChatEngine.open(
                ChatEngine.Configuration(
                    store: InMemoryChatStore(), workingState: .inMemory, providers: .apple, routing: .pinned(.appleOnDevice),
                    callTimeout: CallTimeout(idle: .seconds(30), total: .seconds(90))))
            let events = await engine.events()
            let chat = try await engine.newChat()
            try await engine.send("Reply with just the word: ready", label: .p1, in: chat.id)

            var settled: ChatMessage?
            for await event in events {
                if case .messageUpdated(let message) = event, message.role == .assistant, message.status != .streaming {
                    settled = message
                    break
                }
            }
            let reply = try #require(settled)
            #expect(reply.status == .complete)
            #expect(reply.text.lowercased().contains("ready"))
            #expect(reply.author == .appleOnDevice)
            try await engine.close()
        }
    }
#endif
