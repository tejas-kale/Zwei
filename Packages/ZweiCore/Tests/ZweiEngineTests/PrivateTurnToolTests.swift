import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiSource

/// Tools and Writes in Private Turns (#97): a Private Turn uses the Turn's ChatTools under the same Write rules as a
/// Gemini Turn. A ``ScriptedLocalModelRuntime`` stands in for MLX, asking for tools as the real model would.
@Suite struct PrivateTurnToolTests {
    private let echo = ChatTool(name: "echo", description: "Echoes q", parameters: ["q": "text"]) { args, _ in
        "echo:\(args["q"] ?? "")"
    }

    @Test func privateTurnCallsAReadToolAndUsesItsResult() async throws {
        let local = ScriptedLocalModelRuntime()
        local.script(.toolCall("echo", ["q": "hi"]), .text("The tool said echo:hi."))
        let harness = try await EngineHarness.make(providers: [.gemini()], tools: [echo], localModel: local)

        _ = try await harness.engine.send("Use echo", force: .private)
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text == "The tool said echo:hi.")
        #expect(reply.author?.brain == .private)
        #expect(local.prompts.count == 2)
        let offered = try #require(local.prompts.first?.tools.first { $0.name == "echo" })
        #expect(offered.description == "Echoes q")
        #expect(offered.parametersJSON.contains("\"q\""))
        let second = try #require(local.prompts.last)
        let call = try #require(second.messages.flatMap(\.toolCalls).first)
        #expect(call.name == "echo")
        let result = try #require(second.messages.last)
        #expect(result.role == .tool)
        #expect(result.toolCallID == call.id)
        #expect(result.text.contains("echo:hi"))
    }
}
