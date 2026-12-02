import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WriteProposalsEngineTests {
    @Test func beforeToolAllowsDirectWriteWhenActionAndTargetAreNamed() async throws {
        let annaEmail = GmailMessage(
            id: "msg-anna-1",
            threadID: "t-anna-1",
            sender: "Anna <anna@example.com>",
            subject: "Project update",
            date: "2026-12-02",
            snippet: "Latest update",
            body: "Here is the update."
        )
        let gmailRead = FakeGmailClient(messages: [annaEmail])
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["msg-anna-1": ["INBOX", "UNREAD"]])
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("gmail_search", ["query": "from:Anna"]))
        gemini.script(.toolCall("gmail_archive_message", ["message_id": "msg-anna-1"]))
        gemini.script(.text("Done — archived Anna's last email."))

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                tools: GmailTools.tools(client: gmailRead),
                writeRegistry: registry
            ))
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Archive Anna's last email")
        let reply = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .reply })
        }
        #expect(reply.text.contains("archived"))

        // Write executed immediately without creating a Proposal.
        #expect(!gmailWrite.labels(for: "msg-anna-1").contains("INBOX"))
        let allEntries = try source.newest(50)
        #expect(!allEntries.contains(where: { $0.kind == .proposal }))

        let resultEntry = try #require(allEntries.last(where: { $0.kind == .writeResult }))
        let outcome = try #require(resultEntry.writeResult?.results.first)
        #expect(outcome.succeeded)
        #expect(outcome.url != nil)
        #expect(outcome.undo != nil)
    }

    @Test func beforeToolBlocksGuessedWritesIntoOneAllOrNothingProposalAndPlainReplyConfirmsIt() async throws {
        let annaEmail = GmailMessage(
            id: "msg-anna-2",
            threadID: "t-anna-2",
            sender: "Anna <anna@example.com>",
            subject: "Budget",
            date: "2026-12-02",
            snippet: "Can we confirm?",
            body: "Can we confirm the budget?"
        )
        let gmailRead = FakeGmailClient(messages: [annaEmail])
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["msg-anna-2": ["INBOX", "UNREAD"]])
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("gmail_search", ["query": "from:Anna"]))
        gemini.script(.toolCall("gmail_archive_message", ["message_id": "msg-anna-2"]))
        gemini.script(
            .toolCall(
                "gmail_send_email",
                [
                    "to": "anna@example.com",
                    "subject": "Re: Budget",
                    "body": "Looks good, let's proceed!",
                    "reply_to_message_id": "msg-anna-2",
                    "thread_id": "t-anna-2",
                ]))
        gemini.script(.text("I prepared a Proposal to archive Anna's email and send her a reply."))

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                tools: GmailTools.tools(client: gmailRead),
                writeRegistry: registry
            ))
        defer { Task { try? await runner.close() } }

        // Open-ended instruction leaves action and email body guessed -> both Writes must be blocked.
        _ = try await runner.send("Handle Anna's email for me")
        _ = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .proposal })
        }

        // Zero writes ran during the Turn.
        #expect(gmailWrite.labels(for: "msg-anna-2").contains("INBOX"))
        #expect(gmailWrite.sentMessages.isEmpty)

        // Exactly ONE Proposal holding BOTH Writes.
        let proposals = try source.newest(50).filter { $0.kind == .proposal }
        #expect(proposals.count == 1)
        let proposal = try #require(proposals.first)
        #expect(proposal.proposal?.writes.count == 2)
        #expect(ChatTimeline(try source.newest(50)).proposalState(for: proposal.id) == .open)

        // A plain acceptance reply confirms the latest open Proposal!
        _ = try await runner.send("Yes, go ahead!")

        #expect(!gmailWrite.labels(for: "msg-anna-2").contains("INBOX"))
        #expect(gmailWrite.sentMessages.count == 1)
        #expect(gmailWrite.sentMessages.first?.to == "anna@example.com")

        let entriesAfter = try source.newest(50)
        #expect(entriesAfter.contains(where: { $0.kind == .proposalConfirm && $0.target == proposal.id }))
        let resultEntry = try #require(entriesAfter.last(where: { $0.kind == .writeResult && $0.target == proposal.id }))
        #expect(resultEntry.writeResult?.allSucceeded == true)
        #expect(resultEntry.writeResult?.results.count == 2)
        // Archive has Undo; sent email NEVER has Undo.
        #expect(resultEntry.writeResult?.results[0].undo != nil)
        #expect(resultEntry.writeResult?.results[1].undo == nil)
    }

    @Test func onceAWriteIsHeldForAProposalEveryLaterWriteInTheTurnJoinsIt() async throws {
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: [
            "m-a1": ["INBOX", "UNREAD"], "m-a2": ["INBOX", "UNREAD"],
        ])
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let gemini = ScriptedProvider.gemini()
        // The first Write guesses the action; the second is named in full and would run on its own.
        gemini.script(.toolCall("gmail_mark_read", ["message_id": "m-a1"]))
        gemini.script(.toolCall("gmail_archive_message", ["message_id": "m-a2"]))
        gemini.script(.text("Proposed both changes."))

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(source: source, providers: .scripted([gemini]), writeRegistry: registry))
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Sort out m-a1 and archive m-a2")
        let proposal = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .proposal })
        }

        #expect(proposal.proposal?.writes.map(\.toolName) == ["gmail_mark_read", "gmail_archive_message"])
        #expect(gmailWrite.labels(for: "m-a1") == ["INBOX", "UNREAD"])
        #expect(gmailWrite.labels(for: "m-a2") == ["INBOX", "UNREAD"])
        #expect(!(try source.newest(20).contains(where: { $0.kind == .writeResult })))
    }

    @Test func aPlainYesThatCannotConfirmGoesToTheBrainAsAnOrdinaryMessage() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Write tools are not connected on this device."))
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        _ = try source.append(
            NewEntry(
                kind: .proposal, text: "Proposal: Archive m-x",
                proposal: ProposalPayload(writes: [
                    WriteOperation(
                        service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
                        arguments: ["message_id": "m-x"], summary: "Archive m-x")
                ])))
        // No Write registry: the Proposal cannot be confirmed here.
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(source: source, providers: .scripted([gemini])))
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Yes")
        let reply = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .reply })
        }
        #expect(reply.text.contains("not connected"))
        #expect(!(try source.newest(20).contains(where: { $0.kind == .proposalConfirm })))
    }

    @Test func confirmRereadsTargetAndMakesFreshProposalIfItChanged() async throws {
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["m-stale": ["INBOX", "UNREAD"]])
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("gmail_archive_message", ["message_id": "m-stale"]))
        gemini.script(.text("Proposed archiving the email."))

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                writeRegistry: registry
            ))
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Tidy up my inbox")
        let initialProposal = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .proposal })
        }

        // Target changes remotely before Confirm.
        gmailWrite.setLabels(["INBOX", "STARRED"], for: "m-stale")

        let outcome = try await runner.confirmProposal(initialProposal.id)
        guard case .targetChanged(let freshProposal) = outcome else {
            Issue.record("Expected .targetChanged, got \(outcome)")
            return
        }

        // Zero writes executed; old Proposal is superseded by the fresh one.
        #expect(gmailWrite.labels(for: "m-stale").contains("INBOX"))
        #expect(freshProposal.proposal?.supersedes == initialProposal.id)
        #expect(freshProposal.proposal?.staleReason != nil)

        let timeline = ChatTimeline(try source.newest(50))
        #expect(timeline.proposalState(for: initialProposal.id) == .superseded(by: freshProposal.id))
        #expect(timeline.proposalState(for: freshProposal.id) == .open)

        // Confirming the fresh Proposal now succeeds!
        let secondOutcome = try await runner.confirmProposal(freshProposal.id)
        if case .completed = secondOutcome {
            #expect(!gmailWrite.labels(for: "m-stale").contains("INBOX"))
        } else {
            Issue.record("Expected .completed on fresh Proposal, got \(secondOutcome)")
        }
    }

    @Test func firstDeviceToConfirmClaimsProposalThroughCloudKitAndOtherShowsItDone() async throws {
        let sharedCloud = InMemoryMemoryCloudDatabase()
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["m-claim": ["INBOX"]])
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let sourceA = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let sourceB = try SourceStore.open(at: nil, device: DeviceID("iphone"))

        let proposal = try sourceA.append(
            NewEntry(
                kind: .proposal,
                text: "Proposal: Archive email m-claim",
                proposal: ProposalPayload(writes: [
                    WriteOperation(
                        service: .gmail,
                        kind: .gmailArchive,
                        toolName: "gmail_archive_message",
                        arguments: ["message_id": "m-claim"],
                        summary: "Archive email m-claim"
                    )
                ])
            ))
        // Sync Proposal to Device B.
        try sourceB.insert(proposal)

        let runnerA = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: sourceA,
                providers: .scripted([ScriptedProvider.gemini()]),
                writeRegistry: registry,
                proposalCloud: sharedCloud
            ))
        let runnerB = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: sourceB,
                providers: .scripted([ScriptedProvider.gemini()]),
                writeRegistry: registry,
                proposalCloud: sharedCloud
            ))
        defer {
            Task {
                try? await runnerA.close()
                try? await runnerB.close()
            }
        }

        // Device A confirms first -> claims through CloudKit and executes Write once.
        let outcomeA = try await runnerA.confirmProposal(proposal.id)
        guard case .completed(let resultEntryA) = outcomeA else {
            Issue.record("Expected Device A to complete, got \(outcomeA)")
            return
        }
        #expect(gmailWrite.labelChanges.count == 1)

        // Device B attempts to Confirm before Source syncs -> blocked by CloudKit claim!
        let outcomeB = try await runnerB.confirmProposal(proposal.id)
        #expect(outcomeB == .completedElsewhere(by: DeviceID("mac")))
        #expect(gmailWrite.labelChanges.count == 1)

        // Once Device A's Source entries sync to Device B, Device B shows the Proposal done.
        for entry in try sourceA.entries(after: proposal.id) {
            try sourceB.insert(entry)
        }
        let timelineB = ChatTimeline(try sourceB.newest(50))
        #expect(timelineB.proposalState(for: proposal.id) == .completed(resultEntry: resultEntryA))
    }

    @Test func partialFailureShowsSucceededWritesAndRetriesOnlyRemainingWrites() async throws {
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["m-part": ["INBOX"]])
        let calendarWrite = FakeCalendarWriteClient(events: [
            CalendarEvent(
                id: "e-part", summary: "Sync", start: "2026-12-03T10:00:00Z", end: "2026-12-03T10:30:00Z")
        ])
        calendarWrite.setFailing(eventID: "e-part", shouldFail: true)

        let registry = WriteToolRegistry(gmail: gmailWrite, calendar: calendarWrite)
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let cloud = InMemoryMemoryCloudDatabase()

        let w1 = WriteOperation(
            service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
            arguments: ["message_id": "m-part"], summary: "Archive m-part")
        let w2 = WriteOperation(
            service: .calendar, kind: .calendarMoveEvent, toolName: "calendar_move_event",
            arguments: [
                "event_id": "e-part", "calendar_id": "primary",
                "start": "2026-12-03T14:00:00Z", "end": "2026-12-03T14:30:00Z",
            ],
            summary: "Move Sync to 14:00")
        let proposal = try source.append(
            NewEntry(
                kind: .proposal,
                text: "Proposal (2 writes)",
                proposal: ProposalPayload(writes: [w1, w2])
            ))

        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([ScriptedProvider.gemini()]),
                writeRegistry: registry,
                proposalCloud: cloud
            ))
        defer { Task { try? await runner.close() } }

        let firstOutcome = try await runner.confirmProposal(proposal.id)
        guard case .partiallyFailed(let partialEntry) = firstOutcome else {
            Issue.record("Expected .partiallyFailed, got \(firstOutcome)")
            return
        }
        #expect(partialEntry.writeResult?.results.first(where: { $0.id == w1.id })?.succeeded == true)
        #expect(partialEntry.writeResult?.results.first(where: { $0.id == w2.id })?.succeeded == false)
        #expect(gmailWrite.labelChanges.count == 1)
        #expect(calendarWrite.movedEventIDs.isEmpty)

        // Calendar recovers -> Retry executes ONLY w2, never re-executing w1.
        calendarWrite.setFailing(eventID: "e-part", shouldFail: false)
        let retryOutcome = try await runner.retryProposal(proposal.id)
        guard case .completed(let finalEntry) = retryOutcome else {
            Issue.record("Expected .completed on retry, got \(retryOutcome)")
            return
        }
        #expect(finalEntry.writeResult?.allSucceeded == true)
        #expect(gmailWrite.labelChanges.count == 1)
        #expect(calendarWrite.movedEventIDs == ["e-part"])
        #expect(calendarWrite.event(id: "e-part")?.start == "2026-12-03T14:00:00Z")
    }

    @Test func undoWorksWithinWindowAndExpiresAfterWindowAndCancelRecordsSourceEntry() async throws {
        let nowBox = Mutex(Date(timeIntervalSince1970: 1_760_000_000))
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["m-undo": ["INBOX"]])
        let xWrite = FakeXWriteClient()
        let registry = WriteToolRegistry(gmail: gmailWrite, x: xWrite, undoWindow: 300)
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))

        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([ScriptedProvider.gemini()]),
                writeRegistry: registry,
                clock: { nowBox.withLock { $0 } }
            ))
        defer { Task { try? await runner.close() } }

        // 1. Cancel records a proposalCancel entry and runs nothing.
        let pCancel = try source.append(
            NewEntry(
                kind: .proposal,
                text: "Proposal: Post on X",
                proposal: ProposalPayload(writes: [
                    WriteOperation(
                        service: .x, kind: .xPost, toolName: "x_create_post",
                        arguments: ["text": "Hello"], summary: "Post on X")
                ])
            ))
        try await runner.cancelProposal(pCancel.id)
        #expect(xWrite.createdPosts.isEmpty)
        #expect(try source.entries(targeting: pCancel.id).contains(where: { $0.kind == .proposalCancel }))

        // 2. Reversible write: Undo succeeds within 5 minutes.
        let wUndo = WriteOperation(
            service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
            arguments: ["message_id": "m-undo"], summary: "Archive m-undo")
        let pUndo = try source.append(
            NewEntry(kind: .proposal, text: "Proposal: Archive", proposal: ProposalPayload(writes: [wUndo])))
        guard case .completed(let resultEntry) = try await runner.confirmProposal(pUndo.id) else {
            Issue.record("Expected completed")
            return
        }
        #expect(!gmailWrite.labels(for: "m-undo").contains("INBOX"))

        nowBox.withLock { $0 = $0.addingTimeInterval(120) }
        try await runner.undoWrite(writeID: wUndo.id, in: resultEntry.id)
        #expect(gmailWrite.labels(for: "m-undo").contains("INBOX"))

        // Second undo fails as alreadyUndone.
        await #expect(throws: WriteError.alreadyUndone) {
            try await runner.undoWrite(writeID: wUndo.id, in: resultEntry.id)
        }

        // 3. Expired undo fails after window.
        let wExpired = WriteOperation(
            service: .gmail, kind: .gmailArchive, toolName: "gmail_archive_message",
            arguments: ["message_id": "m-undo"], summary: "Archive m-undo again")
        let pExpired = try source.append(
            NewEntry(kind: .proposal, text: "Proposal: Archive again", proposal: ProposalPayload(writes: [wExpired])))
        guard case .completed(let expiredResult) = try await runner.confirmProposal(pExpired.id) else {
            Issue.record("Expected completed")
            return
        }
        nowBox.withLock { $0 = $0.addingTimeInterval(301) }
        await #expect(throws: WriteError.undoExpired) {
            try await runner.undoWrite(writeID: wExpired.id, in: expiredResult.id)
        }
    }

    @Test func replyToReviseReplacesOpenProposalWithSupersedingProposal() async throws {
        let gmailWrite = FakeGmailWriteClient()
        let registry = WriteToolRegistry(gmail: gmailWrite)

        let gemini = ScriptedProvider.gemini()
        // First Turn: draft email Proposal with subject "Draft"
        gemini.script(
            .toolCall(
                "gmail_send_email",
                ["to": "anna@example.com", "subject": "Draft", "body": "Hi Anna", "reply_to_message_id": "", "thread_id": ""]))
        gemini.script(.text("Here is a Proposal to email Anna."))
        // Second Turn: user replies to revise -> new Proposal with subject "Q4 update"
        gemini.script(
            .toolCall(
                "gmail_send_email",
                ["to": "anna@example.com", "subject": "Q4 update", "body": "Hi Anna", "reply_to_message_id": "", "thread_id": ""]))
        gemini.script(.text("Updated the Proposal with subject Q4 update."))

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let runner = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                writeRegistry: registry
            ))
        defer { Task { try? await runner.close() } }

        _ = try await runner.send("Email Anna about the project")
        let firstProposal = try await eventually(.seconds(10)) {
            try source.newest(20).last(where: { $0.kind == .proposal })
        }

        // Reply with a revision (NOT a plain acceptance!)
        _ = try await runner.send("Yes, but change the subject to Q4 update")
        let revisedProposal = try await eventually(.seconds(10)) {
            let proposals = try source.newest(30).filter { $0.kind == .proposal }
            return proposals.count >= 2 ? proposals.last : nil
        }

        #expect(gmailWrite.sentMessages.isEmpty)
        // The Brain saw the open Proposal it was asked to revise.
        let reviseRequest = try #require(gemini.requests.last(where: { $0.prompt.contains("Q4 update") }))
        #expect(reviseRequest.transcript.contains(where: { $0.text.contains("[Open Proposal") && $0.text.contains("Draft") }))
        #expect(revisedProposal.proposal?.supersedes == firstProposal.id)
        let timeline = ChatTimeline(try source.newest(50))
        #expect(timeline.proposalState(for: firstProposal.id) == .superseded(by: revisedProposal.id))
        #expect(timeline.openProposals.map(\.id) == [revisedProposal.id])
    }
}
