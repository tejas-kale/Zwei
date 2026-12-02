import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Making Workflows and acknowledging Posts from the Chat, through ``TurnRunner`` with ``WorkflowTools``.
@Suite struct WorkflowChatTests {
    @Test func aWatchDraftShowsItsFilterAndRecentMatchesBeforeConfirmation() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let gmail = FakeGmailClient(messages: [GmailMessage(id: "1", threadID: "t", sender: "anna@example.com", subject: "Hello", date: "today", body: "Hi")])
        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("draft_watch", ["workflow_id": "new", "name": "Anna", "prompt": "Tell me", "service": "gmail", "sentence": "Emails from Anna", "filter": "from:anna", "connectors": "gmail", "brain": "auto"]), .text("Please confirm."))
        let harness = try await EngineHarness.make(providers: [gemini], source: source, tools: WorkflowTools.make(source: source, watchPoller: WatchPoller(gmail: gmail)))
        _ = try await harness.engine.send("Tell me when Anna emails")
        _ = try await harness.settledReply()
        let draft = try #require(WorkflowCatalog(try source.entries(ofKinds: [.workflowDraft, .workflowConfirm])).openDrafts.first?.workflow)
        #expect(draft.workflow.watch?.filter == "from:anna")
        #expect(draft.previewItems?.map(\.title) == ["Hello"])
    }

    @Test func askingForAMorningBriefDraftsAWorkflowThatExistsOnceConfirmed() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(
                "draft_workflow",
                [
                    "workflow_id": "new", "name": "Morning brief",
                    "prompt": "Summarise unread email and today's events.", "time": "08:00", "days": "weekdays",
                    "connectors": "gmail, calendar", "brain": "auto",
                ]),
            .text("Here is the Workflow; confirm it to start."))
        let harness = try await EngineHarness.make(
            providers: [gemini], source: source, tools: WorkflowTools.make(source: source))

        let message = try await harness.engine.send("Give me a morning brief at 8 on weekdays")
        _ = try await harness.settledReply()

        let catalogBefore = WorkflowCatalog(try source.entries(ofKinds: [.workflowDraft, .workflowConfirm]))
        let draft = try #require(catalogBefore.openDrafts.first)
        #expect(draft.target == message.id)
        #expect(catalogBefore.workflows.isEmpty)
        let drafted = try #require(draft.workflow?.workflow)
        #expect(drafted.schedule == WorkflowSchedule(hour: 8, minute: 0, weekdays: WorkflowSchedule.Weekday.workdays))
        #expect(drafted.connectors == ["gmail", "calendar"])
        #expect(drafted.pinnedBrain == nil)

        try WorkflowTools.confirmDraft(draft.id, in: source)
        let catalog = WorkflowCatalog(try source.entries(ofKinds: [.workflowDraft, .workflowConfirm]))
        #expect(catalog.workflows.map(\.name) == ["Morning brief"])
        // The draft shows in the Chat; its Confirm folds away.
        #expect(try harness.chat().contains { $0.id == draft.id })
        #expect(!(try harness.chat().contains { $0.kind == .workflowConfirm }))
    }

    @Test func aRelatedMessageStraightAfterAPostAcknowledgesIt() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let post = try source.append(
            NewEntry(
                kind: .post, text: "Anna asked about the budget.",
                post: PostPayload(workflowID: "brief", workflowName: "Morning brief")))
        let gemini = ScriptedProvider.gemini()
        gemini.script(.toolCall("acknowledge_post", ["post": "latest"]), .text("I'll draft a reply to Anna."))
        let harness = try await EngineHarness.make(
            providers: [gemini], source: source, tools: WorkflowTools.make(source: source))

        _ = try await harness.engine.send("Thanks, let's answer Anna")
        _ = try await harness.settledReply()

        let timeline = ChatTimeline(try source.newest(100))
        #expect(timeline.postState(for: post.id) == .acknowledged)
        #expect(timeline.needsYouPosts.isEmpty)
        // The model saw the Post in its history.
        #expect(gemini.requests.first?.transcript.contains { $0.text.contains("Anna asked about the budget.") } == true)
    }
}
