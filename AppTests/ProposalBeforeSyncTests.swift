import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// Drives the same AppModel intents and presentation state that ChatView uses, with Source sync held back.
@MainActor @Suite struct ProposalBeforeSyncTests {
    @Test func completedClaimShowsDoneAndLeavesNeedsYouBeforeSourceSync() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let gmail = FakeGmailWriteClient(labelsByMessage: ["email": ["INBOX"]])
        let registry = WriteToolRegistry(gmail: gmail)
        let mac = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let phone = try SourceStore.open(at: nil, device: DeviceID("iphone"))
        let proposal = try mac.append(NewEntry(
            kind: .proposal, text: "Archive email",
            proposal: ProposalPayload(writes: [WriteOperation(
                service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
                arguments: ["message_id": "email"], summary: "Archive email")])))
        try phone.insert(proposal)
        let runner = try await TurnRunner.open(TurnRunner.Configuration(
            source: mac, providers: .scripted([]), writeRegistry: registry, proposalCloud: cloud))
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(initial: "test"), alertDelivery: .silent)
        await model.start(source: { phone }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]),
                                     writeRegistry: registry, proposalCloud: cloud)
        })
        #expect(model.lastError == nil)
        let initialTimeline = ChatTimeline(model.window)
        #expect(model.openProposals(in: initialTimeline).map(\.id) == [proposal.id])

        guard case .completed = try await runner.confirmProposal(proposal.id) else {
            Issue.record("The Mac did not complete its Writes")
            try await runner.close()
            await model.setGeminiKey("")
            return
        }
        // Tap Confirm on the phone without copying any Confirm or result entries from the Mac.
        model.confirmProposal(proposal.id)
        for _ in 0..<200 {
            if !model.proposalState(proposal.id, in: initialTimeline).isOpen { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let shown = model.proposalState(proposal.id, in: initialTimeline)
        #expect(shown == .completedElsewhere(by: DeviceID("mac")))
        #expect(model.openProposals(in: initialTimeline).isEmpty)
        #expect(model.needsYouCount == 0)
        #expect(model.menuNeedsYou.items.isEmpty)
        #expect(try phone.entries(targeting: proposal.id).isEmpty)
        #expect(gmail.labelChanges.count == 1)

        // The real result takes precedence once Source catches up.
        for entry in try mac.entries(after: proposal.id) { try phone.insert(entry) }
        for _ in 0..<200 {
            if model.window.contains(where: { $0.kind == .writeResult }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        if case .completed = model.proposalState(proposal.id, in: ChatTimeline(model.window)) {} else {
            Issue.record("The synced result did not replace the remote claim state")
        }
        try await runner.close()
        await model.setGeminiKey("")
    }
}
