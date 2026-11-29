import Foundation
import Testing
import ZweiDomain
import ZweiEngine

@Suite struct ChatEngineTests {
    @Test func aSentMessageGetsAStreamedReplyNamingTheModel() async throws {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"], tokensPerSecond: 60)
        apple.script(.text("Hello from the fake on-device model."))
        let harness = try await EngineHarness.make(providers: [apple], model: ModelID(provider: "apple", model: "on-device"))

        let chat = try await harness.engine.newChat()
        try await harness.engine.send("Hi", label: .p1, in: chat.id)
        let reply = try await harness.settledReply(in: chat.id)

        #expect(reply.text == "Hello from the fake on-device model.")
        #expect(reply.status == .complete)
        #expect(reply.author == ModelID(provider: "apple", model: "on-device"))
        // Deltas stream the reply as it is written; the settled message carries the whole text.
        let streamed = harness.streamedText(of: reply.id)
        #expect(!streamed.isEmpty)
        #expect(reply.text.hasPrefix(streamed))
        let messages = try await harness.engine.messages(in: chat.id)
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.first?.text == "Hi")
        #expect(messages.first?.label == .p1)
        #expect(apple.receivedPrompts == ["Hi"])
    }
}
