import Foundation
import Testing
import ZweiConnectors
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

    private func gmailRunner(
        local: ScriptedLocalModelRuntime, messageID: String
    ) async throws -> (TurnRunner, SourceStore, FakeGmailWriteClient) {
        let email = GmailMessage(
            id: messageID, threadID: "t-\(messageID)", sender: "Anna <anna@example.com>", subject: "Budget",
            date: "2026-12-02", snippet: "Can we confirm?", body: "Can we confirm the budget?")
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: [messageID: ["INBOX", "UNREAD"]])
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([.gemini()]),
                tools: GmailTools.tools(client: FakeGmailClient(messages: [email])),
                writeRegistry: WriteToolRegistry(gmail: gmailWrite), localModel: local))
        return (runner, source, gmailWrite)
    }

    @Test func aClearWriteInAPrivateTurnRuns() async throws {
        let local = ScriptedLocalModelRuntime()
        local.script(
            .toolCall("gmail_search", ["query": "from:Anna"]),
            .toolCall("gmail_archive_message", ["message_id": "m-clear"]),
            .text("Archived Anna's last email."))
        let (runner, source, gmailWrite) = try await gmailRunner(local: local, messageID: "m-clear")
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Archive Anna's last email", force: .private)
        let reply = try await eventually(.seconds(10)) { try source.newest(20).last { $0.kind == .reply } }

        #expect(reply.author?.brain == .private)
        #expect(reply.text == "Archived Anna's last email.")
        #expect(!gmailWrite.labels(for: "m-clear").contains("INBOX"))
        let entries = try source.newest(50)
        #expect(!entries.contains { $0.kind == .proposal })
        #expect(entries.last { $0.kind == .writeResult }?.writeResult?.allSucceeded == true)
    }

    @Test func anUnclearWriteInAPrivateTurnBecomesAProposal() async throws {
        let local = ScriptedLocalModelRuntime()
        local.script(
            .toolCall("gmail_search", ["query": "from:Anna"]),
            .toolCall("gmail_archive_message", ["message_id": "m-unclear"]),
            .text("I've proposed archiving Anna's email."))
        let (runner, source, gmailWrite) = try await gmailRunner(local: local, messageID: "m-unclear")
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Handle Anna's email for me", force: .private)
        let proposal = try await eventually(.seconds(10)) { try source.newest(20).last { $0.kind == .proposal } }

        #expect(gmailWrite.labels(for: "m-unclear").contains("INBOX"), "no Write ran during the Turn")
        #expect(proposal.proposal?.writes.count == 1)
        #expect(ChatTimeline(try source.newest(50)).proposalState(for: proposal.id) == .open)
        #expect(!(try source.newest(50)).contains { $0.kind == .writeResult })
    }

    @Test func aMalformedToolCallFailsThePrivateTurnWithNoWrite() async throws {
        let local = ScriptedLocalModelRuntime()
        // Malformed both times: the Turn retries once, as a forced Turn does, then fails.
        let malformed = ScriptedLocalModelRuntime.Reply.toolCall(
            "gmail_archive_message", argumentsJSON: #"{"message_id": "m-bad""#)
        local.script(malformed, malformed)
        let (runner, source, gmailWrite) = try await gmailRunner(local: local, messageID: "m-bad")
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Archive Anna's last email", force: .private)
        let reply = try await eventually(.seconds(10)) { try source.newest(20).last { $0.kind == .reply } }

        #expect(reply.author?.brain == .private)
        guard case .failed(.providerError(let detail)) = reply.status else {
            Issue.record("expected a provider error, got \(String(describing: reply.status))")
            return
        }
        #expect(detail.contains("malformed arguments"))
        #expect(gmailWrite.labels(for: "m-bad").contains("INBOX"))
        let entries = try source.newest(50)
        #expect(!entries.contains { $0.kind == .writeResult || $0.kind == .proposal })
    }

    @Test func aCallToAToolThatWasNotOfferedFailsThePrivateTurn() async throws {
        let local = ScriptedLocalModelRuntime()
        let unoffered = ScriptedLocalModelRuntime.Reply.toolCall("delete_everything", ["confirm": "yes"])
        local.script(unoffered, unoffered)
        let harness = try await EngineHarness.make(providers: [.gemini()], tools: [echo], localModel: local)

        _ = try await harness.engine.send("Use echo", force: .private)
        let reply = try await harness.settledReply()

        guard case .failed(.providerError(let detail)) = reply.status else {
            Issue.record("expected a provider error, got \(String(describing: reply.status))")
            return
        }
        #expect(detail.contains("wasn't offered: delete_everything"))
        #expect(reply.author?.brain == .private)
    }
}
