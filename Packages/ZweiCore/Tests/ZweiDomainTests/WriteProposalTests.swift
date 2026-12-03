import Foundation
import Testing
import ZweiDomain

@Suite struct WriteProposalTests {
    private let deviceA = DeviceID("device-a")
    private let deviceB = DeviceID("device-b")
    private let baseTime = Date(timeIntervalSince1970: 1_760_000_000)

    @Test func undoSupportMatchesServiceRules() {
        // Reversible: read state, labels, archive, calendar moves, bookmarks.
        #expect(WriteKind.gmailArchive.supportsUndo)
        #expect(WriteKind.gmailMarkRead.supportsUndo)
        #expect(WriteKind.gmailMarkUnread.supportsUndo)
        #expect(WriteKind.gmailModifyLabels.supportsUndo)
        #expect(WriteKind.calendarMoveEvent.supportsUndo)
        #expect(WriteKind.githubSetLabels.supportsUndo)
        #expect(WriteKind.xBookmark.supportsUndo)
        #expect(WriteKind.xRemoveBookmark.supportsUndo)
        for kind in [WriteKind.remindersCreate, .remindersComplete, .remindersUncomplete, .remindersReschedule,
                     .remindersEdit, .remindersDelete] {
            #expect(kind.supportsUndo)
        }

        // Never undoable: sent mail and public posts/comments.
        #expect(!WriteKind.gmailSend.supportsUndo)
        #expect(!WriteKind.xPost.supportsUndo)
        #expect(!WriteKind.githubAddComment.supportsUndo)
    }

    @Test func undoWindowExpiresAfterConfiguredDuration() {
        let undo = WriteUndoRecord(
            undoToolName: "gmail_modify_labels",
            undoArguments: ["message_id": "m1", "add_labels": "INBOX"],
            summary: "Move back to Inbox",
            expiresAt: baseTime.addingTimeInterval(WriteUndoRecord.defaultWindow)
        )
        #expect(undo.isAvailable(at: baseTime))
        #expect(undo.isAvailable(at: baseTime.addingTimeInterval(60)))
        #expect(!undo.isAvailable(at: baseTime.addingTimeInterval(WriteUndoRecord.defaultWindow)))
        #expect(!undo.isAvailable(at: baseTime.addingTimeInterval(WriteUndoRecord.defaultWindow + 1)))
    }

    @Test func timelineFoldsProposalConfirmCancelRevisionsResultsAndUndo() throws {
        let write1 = WriteOperation(
            service: .gmail,
            kind: .gmailArchive,
            toolName: "gmail_archive_message",
            arguments: ["message_id": "m1"],
            summary: "Archive Anna's email"
        )
        let write2 = WriteOperation(
            service: .calendar,
            kind: .calendarMoveEvent,
            toolName: "calendar_move_event",
            arguments: ["event_id": "e1", "start": "2026-12-04T15:00:00Z", "end": "2026-12-04T16:00:00Z"],
            summary: "Move Standup to 15:00"
        )

        // Proposal 1 is superseded by Proposal 2 (revision).
        let p1 = SourceEntry(
            kind: .proposal,
            writtenAt: baseTime,
            device: deviceA,
            text: "Proposal: Archive Anna's email",
            proposal: ProposalPayload(writes: [write1])
        )
        let p2 = SourceEntry(
            kind: .proposal,
            writtenAt: baseTime.addingTimeInterval(10),
            device: deviceA,
            text: "Proposal: Archive Anna's email and move Standup",
            proposal: ProposalPayload(writes: [write1, write2], supersedes: p1.id)
        )
        // Proposal 3 is cancelled.
        let p3 = SourceEntry(
            kind: .proposal,
            writtenAt: baseTime.addingTimeInterval(20),
            device: deviceA,
            text: "Proposal: Send email",
            proposal: ProposalPayload(writes: [
                WriteOperation(
                    service: .gmail,
                    kind: .gmailSend,
                    toolName: "gmail_send_email",
                    arguments: ["to": "anna@example.com", "subject": "Hi", "body": "Hello"],
                    summary: "Send email to anna@example.com"
                )
            ])
        )
        let cancel3 = SourceEntry(
            kind: .proposalCancel,
            writtenAt: baseTime.addingTimeInterval(25),
            device: deviceB,
            target: p3.id,
            text: "Cancelled"
        )
        // Proposal 4 stays open.
        let p4 = SourceEntry(
            kind: .proposal,
            writtenAt: baseTime.addingTimeInterval(30),
            device: deviceA,
            text: "Proposal: Bookmark post",
            proposal: ProposalPayload(writes: [
                WriteOperation(
                    service: .x,
                    kind: .xBookmark,
                    toolName: "x_bookmark_post",
                    arguments: ["post_id": "x-1"],
                    summary: "Bookmark post x-1"
                )
            ])
        )

        // Confirm p2 on deviceB, with partial failure then retry completion, and undo write1.
        let confirm2 = SourceEntry(
            kind: .proposalConfirm,
            writtenAt: baseTime.addingTimeInterval(40),
            device: deviceB,
            target: p2.id,
            text: "Confirmed"
        )
        let undo1 = WriteUndoRecord(
            undoToolName: "gmail_modify_labels",
            undoArguments: ["message_id": "m1", "add_labels": "INBOX"],
            summary: "Move back to Inbox",
            expiresAt: baseTime.addingTimeInterval(340)
        )
        let partialResult = SourceEntry(
            kind: .writeResult,
            writtenAt: baseTime.addingTimeInterval(42),
            device: deviceB,
            target: p2.id,
            text: "1 of 2 writes succeeded",
            writeResult: WriteResultPayload(
                proposalID: p2.id,
                results: [
                    WriteExecutionResult(id: write1.id, summary: "Archived Anna's email", url: URL(string: "https://mail.google.com/mail/u/0/#all/m1"), succeeded: true, undo: undo1),
                    WriteExecutionResult(id: write2.id, summary: "Move Standup to 15:00", succeeded: false, errorMessage: "Calendar unavailable"),
                ]
            )
        )
        let undoEntry = SourceEntry(
            kind: .writeUndo,
            writtenAt: baseTime.addingTimeInterval(50),
            device: deviceA,
            target: partialResult.id,
            text: "Undid: Move back to Inbox",
            writeResult: WriteResultPayload(
                proposalID: p2.id,
                results: [WriteExecutionResult(id: write1.id, summary: "Move back to Inbox", succeeded: true)]
            )
        )

        let timeline = ChatTimeline([p1, p2, p3, cancel3, p4, confirm2, partialResult, undoEntry])

        // Control entries fold away; proposals and writeResult stay visible.
        #expect(!timeline.entries.contains(where: { $0.kind == .proposalConfirm }))
        #expect(!timeline.entries.contains(where: { $0.kind == .proposalCancel }))
        #expect(!timeline.entries.contains(where: { $0.kind == .writeUndo }))
        #expect(timeline.entries.contains(where: { $0.id == partialResult.id }))

        #expect(timeline.proposalState(for: p1.id) == .superseded(by: p2.id))
        #expect(timeline.proposalState(for: p2.id) == .partiallyFailed(resultEntry: partialResult))
        #expect(timeline.proposalState(for: p3.id) == .cancelled(by: deviceB, at: cancel3.writtenAt))
        #expect(timeline.proposalState(for: p4.id) == .open)

        #expect(timeline.openProposals.map(\.id) == [p4.id])
        #expect(timeline.latestOpenProposal?.id == p4.id)
        #expect(timeline.isUndone(writeID: write1.id, in: partialResult.id))
        #expect(!timeline.isUndone(writeID: write2.id, in: partialResult.id))

        // Codable round-trip preserves proposal and writeResult payloads.
        let encoded = try JSONEncoder().encode(p2)
        let decoded = try JSONDecoder().decode(SourceEntry.self, from: encoded)
        #expect(decoded == p2)
    }
}
