import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// The per-call approval card: a P2 request reaches OpenRouter only after the user approves that one call, having
/// seen the model, the provider and exactly what would be sent.
@Suite struct ApprovalTests {
    static let sonnet = OpenRouterTests.sonnet
    static let gpt = OpenRouterTests.gpt

    /// A P2 chat whose on-device and PCC calls fail, so routing reaches OpenRouter.
    struct Setup {
        let apple = ScriptedProvider.apple()
        let openRouter = ScriptedOpenRouter()
        let audit = InMemoryAuditLog()
        let harness: EngineHarness
        let chat: ChatSummary

        init(models: [String] = [ApprovalTests.sonnet]) async throws {
            harness = try await EngineHarness.make(
                providers: [apple], openRouter: .scripted(openRouter, models: models), auditLog: audit)
            chat = try await harness.engine.newChat()
        }

        /// Sends a P2 message whose on-device and PCC calls fail, and waits for the n-th approval request.
        func sendNeedingApproval(_ text: String, number n: Int = 1) async throws -> ApprovalRequest {
            apple.script(.failure("The input exceeds the context window: 9000 tokens, limit 8192"), .failure("PCC is down"))
            try await harness.engine.send(text, label: .p2, in: chat.id)
            return try await harness.approvalRequest(number: n, in: chat.id)
        }
    }

    @Test func aP2CallToOpenRouterWaitsForApprovalAndShowsExactlyWhatWouldBeSent() async throws {
        let setup = try await Setup()
        setup.apple.script(.text("Noted."))
        try await setup.harness.engine.send("My GP is Dr Rao", label: .p2, in: setup.chat.id)
        _ = try await setup.harness.settledReply(number: 1, in: setup.chat.id)

        let approval = try await setup.sendNeedingApproval("Draft a letter to her")

        #expect(approval.chatID == setup.chat.id)
        #expect(approval.model == .openRouter(Self.sonnet))
        #expect(approval.provider == "OpenRouter")
        #expect(approval.transcript.map(\.role) == [.user, .assistant, .user])
        #expect(approval.transcript.map(\.text) == ["My GP is Dr Rao", "Noted.", "Draft a letter to her"])
        // Nothing has gone to OpenRouter while the card waits.
        try await Task.sleep(for: .milliseconds(200))
        #expect(setup.openRouter.requests.isEmpty)
        #expect(try await setup.harness.engine.messages(in: setup.chat.id).last?.status == .streaming)

        setup.openRouter.script(.text("Dear Dr Rao, …"))
        try await setup.harness.engine.approve(approval.id)
        let reply = try await setup.harness.settledReply(number: 2, in: setup.chat.id)

        #expect(reply.status == .complete)
        #expect(reply.text == "Dear Dr Rao, …")
        #expect(reply.author == .openRouter(Self.sonnet))
        try await setup.harness.waitFor(.approvalEnded(approval.id))
        let request = try #require(setup.openRouter.requests.first)
        #expect(setup.openRouter.requests.count == 1)
        #expect(request.requiresZeroRetention)
        // What OpenRouter got is what the card showed.
        #expect(request.transcript.map(\.text) == approval.transcript.map(\.text))
        let records = try await eventually(.seconds(5)) {
            let records = try await setup.audit.records()
            return records.contains { $0.model == .openRouter(Self.sonnet) } ? records : nil
        }
        #expect(records.last?.tier == .p2)
        #expect(records.last?.zeroRetention == true)
    }

    @Test func aDeniedApprovalEndsTheReplyWithAClearMessage() async throws {
        let setup = try await Setup()
        let approval = try await setup.sendNeedingApproval("My diagnosis")

        try await setup.harness.engine.deny(approval.id)
        let reply = try await setup.harness.settledReply(in: setup.chat.id)

        #expect(reply.status == .failed(.approvalDenied))
        #expect(ReplyFailure.approvalDenied.message.contains("OpenRouter"))
        #expect(setup.openRouter.requests.isEmpty)
        try await setup.harness.waitFor(.approvalEnded(approval.id))
    }

    @Test func anApprovalCoversOneCallOnly() async throws {
        let setup = try await Setup()
        let first = try await setup.sendNeedingApproval("First")
        setup.openRouter.script(.text("One."))
        try await setup.harness.engine.approve(first.id)
        _ = try await setup.harness.settledReply(number: 1, in: setup.chat.id)

        // The next P2 call to OpenRouter needs a new approval; the old one cannot be used again.
        let second = try await setup.sendNeedingApproval("Second", number: 2)
        #expect(second.id != first.id)
        await #expect(throws: ChatEngineError.noPendingApproval(first.id)) {
            try await setup.harness.engine.approve(first.id)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(setup.openRouter.requests.map(\.prompt) == ["First"])

        try await setup.harness.engine.deny(second.id)
        #expect(try await setup.harness.settledReply(number: 2, in: setup.chat.id).status == .failed(.approvalDenied))
        #expect(setup.openRouter.requests.map(\.prompt) == ["First"])
    }

    @Test func aRateLimitOnAnApprovedCallAsksAgainBeforeTheNextModel() async throws {
        let setup = try await Setup(models: [Self.sonnet, Self.gpt])
        let first = try await setup.sendNeedingApproval("My diagnosis")
        setup.openRouter.script(.rateLimited, .text("From GPT."))
        try await setup.harness.engine.approve(first.id)

        let second = try await setup.harness.approvalRequest(number: 2, in: setup.chat.id)
        #expect(second.model == .openRouter(Self.gpt))
        try await Task.sleep(for: .milliseconds(200))
        #expect(setup.openRouter.requests.map(\.model) == [Self.sonnet])

        try await setup.harness.engine.approve(second.id)
        let reply = try await setup.harness.settledReply(in: setup.chat.id)
        #expect(reply.author == .openRouter(Self.gpt))
        #expect(setup.openRouter.requests.map(\.model) == [Self.sonnet, Self.gpt])
    }

    @Test func stoppingWhileAnApprovalWaitsStopsTheReplyAndSendsNothing() async throws {
        let setup = try await Setup()
        let approval = try await setup.sendNeedingApproval("My diagnosis")

        try await setup.harness.engine.stop(in: setup.chat.id)

        #expect(try await setup.harness.settledReply(in: setup.chat.id).status == .stopped)
        try await setup.harness.waitFor(.approvalEnded(approval.id))
        await #expect(throws: ChatEngineError.noPendingApproval(approval.id)) {
            try await setup.harness.engine.approve(approval.id)
        }
        #expect(setup.openRouter.requests.isEmpty)
    }

    /// The engine's own guarantee, whatever the router says: across many P2 turns with every Apple call failing and
    /// nobody approving, OpenRouter receives nothing.
    @Test func p2NeverReachesOpenRouterWithoutApproval() async throws {
        let setup = try await Setup(models: [Self.sonnet, Self.gpt])
        setup.openRouter.script(.text("Must never be sent."))
        for turn in 1...3 {
            let approval = try await setup.sendNeedingApproval("Secret \(turn)", number: turn)
            if turn == 2 {
                try await setup.harness.engine.stop(in: setup.chat.id)
            } else {
                try await setup.harness.engine.deny(approval.id)
            }
            _ = try await setup.harness.settledReply(number: turn, in: setup.chat.id)
        }
        // Retrying asks again; asking a stronger model is refused outright.
        setup.apple.script(.failure("Still failing"), .failure("Still failing"))
        try await setup.harness.engine.retry(in: setup.chat.id)
        let again = try await setup.harness.approvalRequest(number: 4, in: setup.chat.id)
        try await setup.harness.engine.deny(again.id)
        _ = try await setup.harness.settledReply(number: 4, in: setup.chat.id)
        await #expect(throws: ChatEngineError.noStrongerModel(setup.chat.id)) {
            try await setup.harness.engine.askStronger(in: setup.chat.id)
        }

        try await Task.sleep(for: .milliseconds(300))
        #expect(setup.openRouter.requests.isEmpty)
    }

    @Test func anApprovalCardIncludesToolResultsInContext() async throws {
        let emailTool = ChatTool(
            name: "read_email", description: "Read an email", parameters: ["query": "Search query"], outputTier: .p2
        ) { _ in
            "From: landlord@example.com\nSubject: Rent\nBody: Rent goes up to 1500 EUR in May."
        }
        let apple = ScriptedProvider.apple()
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple], openRouter: .scripted(openRouter, models: [Self.sonnet]), tools: [emailTool])
        let chat = try await harness.engine.newChat()

        // Turn 1: P1 chat calls a P2 tool, tainting the chat and putting the tool result in context.
        apple.script(
            .toolCall("read_email", ["query": "landlord"]),
            .text("Your rent goes up in May."))
        try await harness.engine.send("What did my landlord send?", label: .p1, in: chat.id)
        _ = try await harness.settledReply(number: 1, in: chat.id)

        // Turn 2: P2 chat overflows on-device and PCC fails, so OpenRouter approval is requested.
        apple.script(.failure("The input exceeds the context window: 9000 tokens, limit 8192"), .failure("PCC is down"))
        try await harness.engine.send("Draft a reply to him", label: .p1, in: chat.id)
        let approval = try await harness.approvalRequest(number: 1, in: chat.id)

        // The approval card must show the tool result that would also be sent to OpenRouter.
        #expect(approval.transcript.contains {
            $0.role == .tool(name: "read_email") && $0.text.contains("Rent goes up to 1500 EUR in May.")
        })
        #expect(approval.transcript.first == ApprovalRequest.Turn(role: .user, text: "What did my landlord send?"))
        #expect(approval.transcript.last == ApprovalRequest.Turn(role: .user, text: "Draft a reply to him"))

        // Once approved, OpenRouter actually receives that tool result on the wire.
        openRouter.script(.text("Dear landlord, …"))
        try await harness.engine.approve(approval.id)
        let reply = try await harness.settledReply(number: 2, in: chat.id)
        #expect(reply.status == .complete)
        let sent = try #require(openRouter.requests.first)
        #expect(sent.toolResults.contains { $0.contains("Rent goes up to 1500 EUR in May.") })
    }
}
