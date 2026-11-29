import Foundation
import Testing
import ZweiDomain
import ZweiEngine

/// Email summary comparison runs only on Apple's on-device and PCC models, records P2 `.summarise` audit entries,
/// never silently truncates oversized emails, and never touches OpenRouter.
@Suite struct EmailSummaryTests {
    static let sampleEmail = GmailMessage(
        id: "msg-101",
        threadID: "thread-101",
        sender: "alice@example.com",
        recipients: ["owner@example.com"],
        subject: "Q4 budget review on Thursday",
        date: "Wed, 14 Oct 2026 10:15:00 +0000",
        snippet: "Please review the attached spreadsheet before Thursday's meeting.",
        body: "Hi, please review the Q4 budget spreadsheet before Thursday's 14:00 meeting. Key decision: server spend."
    )

    @Test func summariseEmailCallsRequestedAppleModelAndAuditsAsP2SummariseWithoutContent() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(
            .text("Alice asks you to review the Q4 budget spreadsheet before Thursday 14:00."),
            .text("Q4 budget review is Thursday at 14:00; review the spreadsheet focusing on server spend.")
        )
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(providers: [apple], auditLog: audit)

        let onDevice = await harness.engine.summariseEmail(Self.sampleEmail, on: .onDevice)
        let pcc = await harness.engine.summariseEmail(Self.sampleEmail, on: .privateCloudCompute)

        #expect(onDevice.target == .onDevice)
        #expect(onDevice.model == .appleOnDevice)
        #expect(onDevice.status == .summarised("Alice asks you to review the Q4 budget spreadsheet before Thursday 14:00."))
        #expect(onDevice.durationMs >= 0)

        #expect(pcc.target == .privateCloudCompute)
        #expect(pcc.model == .applePrivateCloudCompute)
        #expect(
            pcc.status
                == .summarised("Q4 budget review is Thursday at 14:00; review the spreadsheet focusing on server spend.")
        )
        #expect(pcc.durationMs >= 0)

        let records = try await eventually(.seconds(5)) {
            let records = await audit.records()
            return records.count >= 2 ? records : nil
        }
        #expect(records.count == 2)
        #expect(records.map(\.kind) == [.summarise, .summarise])
        #expect(records.map(\.tier) == [.p2, .p2])
        #expect(records.map(\.model) == [.appleOnDevice, .applePrivateCloudCompute])
        #expect(records.map(\.zeroRetention) == [true, true])
        #expect(records.map(\.succeeded) == [true, true])

        let encodedAudit = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for forbidden in ["alice@example.com", "Q4 budget", "server spend", Self.sampleEmail.id] {
            #expect(!encodedAudit.localizedCaseInsensitiveContains(forbidden))
        }
    }

    @Test func openRouterIsNeverCalledEvenWhenAppleModelsFailOrPccIsUnentitled() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(
            .failure("On-device model unavailable"),
            .failure("Private Cloud Compute quota limit reached until tomorrow")
        )
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.text("OpenRouter must never be called."))
        let audit = InMemoryAuditLog()

        let harness = try await EngineHarness.make(
            providers: [apple],
            routing: .byTier(privateCloudCompute: .entitled),
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet]),
            auditLog: audit
        )
        try await harness.engine.setOpenRouterKey("sk-or-test-key")

        let comparison = await harness.engine.compareEmailSummaries(for: Self.sampleEmail)
        if case .failed = comparison.onDevice.status {} else {
            Issue.record("Expected on-device failure, got \(comparison.onDevice.status)")
        }
        if case .failed = comparison.privateCloudCompute.status {} else {
            Issue.record("Expected PCC failure, got \(comparison.privateCloudCompute.status)")
        }
        #expect(openRouter.requests.isEmpty)

        // Also verify when PCC entitlement is missing: on-device runs, PCC fails locally, OpenRouter is untouched.
        let apple2 = ScriptedProvider.apple()
        apple2.script(.text("On-device summary works without PCC entitlement."))
        let openRouter2 = ScriptedOpenRouter()
        openRouter2.script(.text("Must not be called."))
        let unentitled = try await EngineHarness.make(
            providers: [apple2],
            routing: .byTier(privateCloudCompute: .missingEntitlement),
            openRouter: .scripted(openRouter2, models: [OpenRouterTests.sonnet])
        )
        try await unentitled.engine.setOpenRouterKey("sk-or-test-key")

        let unentitledComparison = await unentitled.engine.compareEmailSummaries(for: Self.sampleEmail)
        #expect(unentitledComparison.onDevice.status == .summarised("On-device summary works without PCC entitlement."))
        if case .failed = unentitledComparison.privateCloudCompute.status {} else {
            Issue.record("Expected PCC failure without entitlement, got \(unentitledComparison.privateCloudCompute.status)")
        }
        #expect(openRouter2.requests.isEmpty)
    }

    @Test func oversizedEmailIsMarkedTooLongForOnDeviceWithoutTruncatingAndStillRunsOnPcc() async throws {
        let tailMarker = "END-OF-LONG-EMAIL-MARKER-98765"
        // ~40,000 bytes (~10,000 estimated tokens), exceeding the 8,192-token on-device context window.
        let longBody = String(repeating: "Quarterly financial line item details and commentary. ", count: 750) + tailMarker
        let longEmail = GmailMessage(
            id: "msg-long-1",
            threadID: "thread-long-1",
            sender: "finance@example.com",
            subject: "Full annual report",
            date: "Thu, 15 Oct 2026 08:00:00 +0000",
            body: longBody
        )

        let apple = ScriptedProvider.apple()
        apple.script(.text("PCC summarised the full annual report."))
        let openRouter = ScriptedOpenRouter()
        let harness = try await EngineHarness.make(
            providers: [apple],
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet])
        )
        try await harness.engine.setOpenRouterKey("sk-or-test-key")

        let comparison = await harness.engine.compareEmailSummaries(for: longEmail)

        #expect(comparison.onDevice.status == .tooLongForContext)
        #expect(comparison.onDevice.estimatedInputTokens > EmailSummaryLimits.onDeviceMaxInputTokens)
        #expect(comparison.privateCloudCompute.status == .summarised("PCC summarised the full annual report."))

        // Only PCC was called (pre-check prevented calling on-device), and the full untruncated body was sent.
        #expect(apple.requests.count == 1)
        #expect(apple.receivedPrompts.first?.contains(tailMarker) == true)
        #expect(openRouter.requests.isEmpty)
    }

    @Test func providerContextOverflowErrorIsReportedAsTooLongForContext() async throws {
        let apple = ScriptedProvider.apple()
        apple.script(.failure("The request exceeds the context window for this model"))
        let openRouter = ScriptedOpenRouter()
        let audit = InMemoryAuditLog()
        let harness = try await EngineHarness.make(
            providers: [apple],
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet]),
            auditLog: audit
        )
        try await harness.engine.setOpenRouterKey("sk-or-test-key")

        let result = await harness.engine.summariseEmail(Self.sampleEmail, on: .onDevice)

        #expect(result.status == .tooLongForContext)
        #expect(openRouter.requests.isEmpty)

        let records = try await eventually(.seconds(5)) {
            let records = await audit.records()
            return records.isEmpty ? nil : records
        }
        #expect(records.count == 1)
        #expect(records[0].kind == .summarise)
        #expect(records[0].tier == .p2)
        #expect(records[0].model == .appleOnDevice)
        #expect(records[0].succeeded == false)
    }
}
