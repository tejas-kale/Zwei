import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

/// Drives Runs through ``WorkflowRunner``'s public API on in-memory Source, a shared in-memory CloudKit and a
/// scripted Gemini; observes them through Source, the claim and what the model was sent.
@Suite struct WorkflowRunnerTests {
    let mac = DeviceID("mac")
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    final class Clock: Sendable {
        let now: Mutex<Date>
        init(_ start: Date) { now = Mutex(start) }
        func read() -> Date { now.withLock { $0 } }
        func set(_ date: Date) { now.withLock { $0 = date } }
    }

    struct Setup {
        let source: SourceStore
        let cloud: InMemoryMemoryCloudDatabase
        let gemini: ScriptedProvider
        let router: ScriptedRouter
        let clock: Clock
        let runner: WorkflowRunner
    }

    func setUp(
        workflow: Workflow? = nil, notes: [TopicNote] = [], tools: [ChatTool] = [], writes: WriteToolRegistry? = nil,
        contextCap: Int = WorkflowRunner.defaultContextCap, retryPolicy: WorkflowRetryPolicy = WorkflowRetryPolicy(),
        source existing: SourceStore? = nil, cloud: InMemoryMemoryCloudDatabase = InMemoryMemoryCloudDatabase(),
        device: DeviceID? = nil, overdueAfter: TimeInterval = 0,
        onRunActivity: (@Sendable (WorkflowRunActivity) async -> Void)? = nil
    ) throws -> Setup {
        let clock = Clock(at(1, 9))
        let source = try existing ?? SourceStore.open(at: nil, device: device ?? mac, clock: clock.read)
        if let workflow { try confirm(workflow, in: source) }
        let gemini = ScriptedProvider.gemini()
        let router = ScriptedRouter(default: .lite)
        let runner = WorkflowRunner(
            WorkflowRunner.Configuration(
                source: source, notes: InMemoryNoteStore(notes: notes), cloud: cloud, providers: .scripted([gemini]),
                router: router, tools: tools, writeRegistry: writes, contextCap: contextCap,
                retryPolicy: retryPolicy, overdueAfter: overdueAfter, calendar: calendar, clock: clock.read,
                onRunActivity: onRunActivity))
        return Setup(source: source, cloud: cloud, gemini: gemini, router: router, clock: clock, runner: runner)
    }

    func confirm(_ workflow: Workflow, in source: SourceStore) throws {
        let draft = try source.append(
            NewEntry(kind: .workflowDraft, text: workflow.name, workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
    }

    func brief(pinned: Brain? = nil, connectors: [String] = ["gmail"]) -> Workflow {
        Workflow(
            id: "brief", name: "Morning brief", prompt: "Summarise my unread email.",
            schedule: WorkflowSchedule(hour: 8, minute: 0), connectors: connectors, pinnedBrain: pinned)
    }

    func posts(_ source: SourceStore) throws -> [SourceEntry] {
        try source.newest(200).filter { $0.kind == .post }
    }

    // MARK: Due times

    @Test func nothingRunsBeforeItsFirstDueTimeAfterConfirming() async throws {
        let setup = try setUp(workflow: brief())
        // Confirmed at 09:00 on 1 December: that day's 08:00 has passed but predates the Workflow.
        #expect(await setup.runner.runDue().isEmpty)
        #expect(setup.gemini.requests.isEmpty)
    }

    // MARK: A Run's Post

    @Test(arguments: [false, true])
    func scheduledRunReadsBothAccountsUnlessScoped(scoped: Bool) async throws {
        let personal = FakeGmailClient(messages: [
            GmailMessage(id: "m", threadID: "t", sender: "a@example.com", subject: "Personal inbox",
                         date: "2026-12-02", body: "Personal")
        ])
        let work = FakeGmailClient(messages: [
            GmailMessage(id: "m", threadID: "t", sender: "a@example.com", subject: "Work inbox",
                         date: "2026-12-02", body: "Work")
        ])
        let accounts = [
            GoogleConnectorAccount(email: "personal@example.com", gmail: personal),
            GoogleConnectorAccount(email: "work@example.com", gmail: work),
        ]
        let tools = GoogleReadTools.make(gmail: personal, calendar: FakeCalendarClient(), accounts: { accounts })
        var workflow = brief()
        if scoped { workflow.googleAccount = "work@example.com" }
        let setup = try setUp(workflow: workflow, tools: tools)
        setup.gemini.script(.toolCall("gmail_search", ["query": ""]), .text("Here's your brief."))
        setup.clock.set(at(2, 8))
        let outcomes = await setup.runner.runDue()
        let post = try #require(try posts(setup.source).first)
        #expect(outcomes == [.posted(post.id)])
        let result = try #require(post.toolResults.first?.text)
        #expect(result.contains("Work inbox"))
        #expect(result.contains("Personal inbox") != scoped)
        #expect(personal.searchQueries.isEmpty == scoped)
    }

    @Test func aDueRunPostsOnceWithItsToolResultsAndFoldsInUnacknowledgedPosts() async throws {
        let mail = FakeGmailClient(messages: [
            GmailMessage(
                id: "m1", threadID: "t1", sender: "Anna <anna@example.com>", subject: "Budget", date: "2026-12-02",
                snippet: "Can we confirm?", body: "Can we confirm the budget?")
        ])
        let core = TopicNote(id: "core", title: "Core", body: "Tejas lives in Berlin.", updatedAt: at(1, 8), isCore: true)
        let setup = try setUp(workflow: brief(), notes: [core], tools: GmailTools.tools(client: mail))
        setup.gemini.script(.toolCall("gmail_search", ["query": "from:Anna"]), .text("Anna asks about the budget."))
        setup.clock.set(at(2, 8, 0))
        let first = await setup.runner.runDue()
        let firstPost = try #require(try posts(setup.source).first)
        #expect(first == [.posted(firstPost.id)])
        #expect(firstPost.text == "Anna asks about the budget.")
        #expect(firstPost.post?.workflowID == "brief")
        #expect(firstPost.post?.workflowName == "Morning brief")
        #expect(firstPost.post?.dueAt == at(2, 8))
        #expect(firstPost.toolResults.map(\.toolName) == ["gmail_search"])
        // The Item it read hangs off a tool call that points at the Post.
        let toolCall = try #require(try setup.source.newest(200).first { $0.kind == .toolCall })
        #expect(toolCall.target == firstPost.id)

        // The Run started fresh from Core and the prompt.
        let prompt = try #require(setup.gemini.requests.first?.transcript.first?.text)
        #expect(prompt.contains("Tejas lives in Berlin."))
        #expect(prompt.contains("Summarise my unread email."))

        // Due again later the same day: nothing new.
        setup.clock.set(at(2, 12))
        #expect(await setup.runner.runDue().isEmpty)

        // The next day folds in the unacknowledged Post and supersedes it.
        setup.gemini.script(.text("Still waiting on Anna."))
        setup.clock.set(at(3, 8, 1))
        _ = await setup.runner.runDue()
        let second = try #require(try posts(setup.source).last)
        #expect(second.post?.supersedes == [firstPost.id])
        let secondPrompt = try #require(setup.gemini.requests.last?.transcript.first?.text)
        #expect(secondPrompt.contains("Anna asks about the budget."))
        let timeline = ChatTimeline(try setup.source.newest(200))
        #expect(timeline.postState(for: firstPost.id) == .superseded(by: second.id))
    }

    @Test func eachRunReportsItsStartAndHowItEnded() async throws {
        let reported = Mutex<[WorkflowRunActivity]>([])
        let setup = try setUp(workflow: brief(connectors: [])) { activity in reported.withLock { $0.append(activity) } }
        setup.gemini.script(.text("Monday."), .text(WorkflowRunner.nothingToPost))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        setup.clock.set(at(3, 8))
        _ = await setup.runner.runDue()
        #expect(reported.withLock { $0 } == [
            .started(workflowID: "brief", workflowName: "Morning brief"), .ended(workflowID: "brief", ending: .posted),
            .started(workflowID: "brief", workflowName: "Morning brief"), .ended(workflowID: "brief", ending: .quiet),
        ])
    }

    @Test func anAcknowledgedPostIsNotFoldedIntoTheNextRun() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text("Monday."), .text("Tuesday."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        let monday = try #require(try posts(setup.source).first)
        try setup.source.append(.reaction("👍", targeting: monday.id))
        setup.clock.set(at(3, 8))
        _ = await setup.runner.runDue()
        #expect(try posts(setup.source).last?.post?.supersedes == nil)
        let tuesdayPrompt = setup.gemini.requests.last?.transcript.first?.text ?? ""
        #expect(!tuesdayPrompt.contains("Monday."), "\(tuesdayPrompt)")
    }

    @Test func aRunsPromptGivesTheCurrentDateWeekdayTimeAndTimeZone() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text("Brief."))
        setup.clock.set(at(2, 8, 5))
        _ = await setup.runner.runDue()
        let prompt = try #require(setup.gemini.requests.first?.transcript.first?.text)
        #expect(prompt.contains("[Now: Wednesday 2 December 2026, 08:05, Europe/Berlin (UTC+01:00)]"), "\(prompt)")
    }

    @Test func aMissedDayIsCoveredByOneLateRun() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text("Catch-up."))
        setup.clock.set(at(4, 10))
        #expect(await setup.runner.runDue().count == 1)
        let post = try #require(try posts(setup.source).first)
        #expect(post.post?.dueAt == at(4, 8))
        #expect(post.post?.wasLate == true)
        #expect(setup.gemini.requests.first?.transcript.first?.text.contains("late") == true)
    }

    @Test func oneLateRunCoversEveryTimeMissedSinceTheLastRun() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text("Wednesday's brief."), .text("Catch-up for three mornings."), .text("Saturday."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        #expect(try posts(setup.source).first?.post?.coveredDueTimes == nil)

        // Asleep from Thursday to Saturday 10:00: one Run, for Saturday 08:00, covering Thursday and Friday too.
        setup.clock.set(at(5, 10))
        #expect(await setup.runner.runDue().count == 1)
        let late = try #require(try posts(setup.source).first { $0.post?.dueAt == at(5, 8) })
        #expect(late.post?.wasLate == true)
        #expect(late.post?.coveredDueTimes == 3)
        let prompt = try #require(setup.gemini.requests.last?.transcript.first?.text)
        #expect(prompt.contains("3 scheduled times"), "\(prompt)")

        // Nothing more that day; Sunday runs on time again.
        setup.clock.set(at(5, 10, 5))
        #expect(await setup.runner.runDue().isEmpty)
        setup.clock.set(at(6, 8))
        _ = await setup.runner.runDue()
        let sunday = try #require(try posts(setup.source).first { $0.post?.dueAt == at(6, 8) })
        #expect(sunday.post?.wasLate == nil)
        #expect(sunday.post?.coveredDueTimes == nil)
        #expect(try posts(setup.source).count == 3)
    }

    @Test func aRunThatDiesLeavesNoPostAndIsRedoneFromScratch() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        // The Mac claimed 08:00 and was killed mid-Run: its claim is never renewed or settled.
        _ = try await WorkflowClaimManager(cloud: cloud).tryClaim(
            workflowID: "brief", due: at(2, 8), by: mac, now: at(2, 8))
        let mail = FakeGmailClient(messages: [
            GmailMessage(
                id: "m1", threadID: "t1", sender: "Anna <anna@example.com>", subject: "Budget", date: "2026-12-02",
                snippet: "Can we confirm?", body: "Can we confirm the budget?")
        ])
        let iphone = try setUp(
            workflow: brief(), tools: GmailTools.tools(client: mail), cloud: cloud, device: DeviceID("iphone"))
        // The dead Run's tool call had reached Source (and synced) before it died.
        try iphone.source.append(
            NewEntry(
                kind: .toolCall, target: WorkflowRunner.postID(workflowID: "brief", due: at(2, 8)),
                text: "gmail_search", toolCall: ToolCallPayload(toolName: "gmail_search", runAttempt: 1)))

        iphone.clock.set(at(2, 8, 3))
        #expect(await iphone.runner.runDue().isEmpty)
        #expect(try posts(iphone.source).isEmpty)
        #expect(!ChatTimeline(try iphone.source.newest(200)).entries.contains { $0.kind == .toolCall })

        // Once the claim expires the Run starts again from the prompt, as a second attempt.
        iphone.gemini.script(.toolCall("gmail_search", ["query": "from:Anna"]), .text("Anna asks about the budget."))
        iphone.clock.set(at(2, 8, 6))
        let outcome = await iphone.runner.runDue()
        let post = try #require(try posts(iphone.source).first)
        #expect(outcome == [.posted(post.id)])
        #expect(post.post?.attempt == 2)
        #expect(iphone.gemini.requests.first?.transcript.count == 1)
        // Only the finished attempt's tool call shows beside the Post.
        let shown = ChatTimeline(try iphone.source.newest(200)).entries
        #expect(shown.filter { $0.kind == .toolCall }.map { $0.toolCall?.runAttempt } == [2])
        #expect(try posts(iphone.source).count == 1)
    }

    @Test func aScheduledPostsRecordIDDerivesFromWorkflowAndDueTime() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text("Brief."))
        setup.clock.set(at(2, 8, 4))
        _ = await setup.runner.runDue()
        let post = try #require(try posts(setup.source).first)
        let record = try SourceSyncSchema.record(for: post)
        // Any device computes the same record name for (Workflow, due time), and a different one for anything else.
        #expect(record.id.name == WorkflowRunner.postID(workflowID: "brief", due: at(2, 8)).description)
        #expect(record.id.name != WorkflowRunner.postID(workflowID: "brief", due: at(3, 8)).description)
        #expect(record.id.name != WorkflowRunner.postID(workflowID: "review", due: at(2, 8)).description)
    }

    @Test func twoDevicesDueAtTheSameMomentPostOnce() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let mac = try setUp(workflow: brief(connectors: []), cloud: cloud)
        let iphone = try setUp(workflow: brief(connectors: []), cloud: cloud, device: DeviceID("iphone"))
        mac.gemini.script(.text("From the Mac."))
        iphone.gemini.script(.text("From the iPhone."))
        mac.clock.set(at(2, 8))
        iphone.clock.set(at(2, 8))
        async let fromMac = mac.runner.runDue()
        async let fromPhone = iphone.runner.runDue()
        let outcomes = await fromMac + fromPhone
        #expect(outcomes.count == 1)
        #expect(try posts(mac.source).count + posts(iphone.source).count == 1)
    }

    @Test func aDeviceThatOnlyCatchesUpLeavesFreshRunsToTheMac() async throws {
        let setup = try setUp(workflow: brief(connectors: []), overdueAfter: 5 * 60)
        setup.gemini.script(.text("Caught up."))
        setup.clock.set(at(2, 8, 2))
        #expect(await setup.runner.runDue().isEmpty)
        setup.clock.set(at(2, 8, 5))
        #expect(await setup.runner.runDue().count == 1)
    }

    @Test func theNextDueTimeIsTheEarliestAcrossWorkflows() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        try confirm(
            Workflow(
                id: "review", name: "Evening review", prompt: "Review the day.",
                schedule: WorkflowSchedule(hour: 18, minute: 30), connectors: []),
            in: setup.source)
        #expect(setup.runner.nextDueTime(after: at(2, 9)) == at(2, 18, 30))
        #expect(setup.runner.nextDueTime(after: at(2, 19)) == at(3, 8))
    }

    @Test func aQuietRunEndsWithNoPost() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.gemini.script(.text(WorkflowRunner.nothingToPost))
        setup.clock.set(at(2, 8))
        #expect(await setup.runner.runDue() == [.quiet])
        #expect(try posts(setup.source).isEmpty)
        setup.clock.set(at(2, 8, 30))
        #expect(await setup.runner.runDue().isEmpty)
    }

    @Test func anotherDevicesPostForTheSameDueTimeIsNotRepeated() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let mac = try setUp(workflow: brief(connectors: []), cloud: cloud)
        mac.gemini.script(.text("From the Mac."))
        mac.clock.set(at(2, 8))
        _ = await mac.runner.runDue()
        let post = try #require(try posts(mac.source).first)
        #expect(post.id == WorkflowRunner.postID(workflowID: "brief", due: at(2, 8)))

        // The iPhone shares the claim (and, once synced, the Workflow): it does not run the same due time again.
        let iphone = try setUp(workflow: brief(connectors: []), cloud: cloud, device: DeviceID("iphone"))
        iphone.clock.set(at(2, 8, 2))
        #expect(await iphone.runner.runDue().isEmpty)
        #expect(iphone.gemini.requests.isEmpty)
    }

    // MARK: Brains

    @Test func unpinnedRunsAreRoutedBetweenLiteAndHydrogenOnly() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.router.script(.neon)
        setup.gemini.script(.text("Done."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        #expect(setup.router.requests.count == 1)
        #expect(try posts(setup.source).first?.author == Brain.hydrogen.model)
    }

    @Test func aPinnedWorkflowRunsOnItsBrainWithoutRouting() async throws {
        let setup = try setUp(workflow: brief(pinned: .neon, connectors: []))
        setup.gemini.script(.text("Deep thoughts."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        #expect(setup.router.requests.isEmpty)
        #expect(try posts(setup.source).first?.author == Brain.neon.model)
    }

    @Test func aWorkflowPinnedToPrivateIsRoutedAmongGeminiBrainsInstead() async throws {
        let setup = try setUp(workflow: brief(pinned: .private, connectors: []))
        setup.router.script(.lite)
        setup.gemini.script(.text("Done."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        #expect(setup.router.requests.count == 1)
        #expect(try posts(setup.source).first?.author == Brain.lite.model)
    }

    @Test func aRoutedPrivateBrainFallsBackToHydrogen() async throws {
        let setup = try setUp(workflow: brief(connectors: []))
        setup.router.script(.private)
        setup.gemini.script(.text("Done."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()
        #expect(try posts(setup.source).first?.author == Brain.hydrogen.model)
    }

    // MARK: Never writes

    @Test func aRunNeverWritesButMayEndItsPostWithAProposal() async throws {
        let message = GmailMessage(
            id: "m9", threadID: "t9", sender: "Shop <news@shop.example>", subject: "Sale", date: "2026-12-02",
            snippet: "Sale", body: "Sale")
        let gmailWrite = FakeGmailWriteClient(labelsByMessage: ["m9": ["INBOX"]])
        let setup = try setUp(
            workflow: brief(), tools: GmailTools.tools(client: FakeGmailClient(messages: [message])),
            writes: WriteToolRegistry(gmail: gmailWrite))
        setup.gemini.script(
            .toolCall("gmail_search", ["query": "is:unread"]),
            .toolCall("gmail_archive_message", ["message_id": "m9"]),
            .text("One newsletter; I propose archiving it."))
        setup.clock.set(at(2, 8))
        _ = await setup.runner.runDue()

        #expect(gmailWrite.labels(for: "m9").contains("INBOX"))
        let post = try #require(try posts(setup.source).first)
        let proposal = try #require(try setup.source.newest(200).first { $0.kind == .proposal })
        #expect(proposal.target == post.id)
        #expect(proposal.proposal?.writes.map(\.toolName) == ["gmail_archive_message"])
        #expect(!(try setup.source.newest(200).contains { $0.kind == .writeResult }))
    }

    // MARK: Context cap and failures

    @Test func hittingTheContextCapFailsTheRun() async throws {
        let core = TopicNote(
            id: "core", title: "Core", body: String(repeating: "word ", count: 400), updatedAt: at(1, 8), isCore: true)
        let setup = try setUp(workflow: brief(connectors: []), notes: [core], contextCap: 100)
        setup.gemini.script(.text("Should not be asked."))
        setup.clock.set(at(2, 8))
        let outcome = await setup.runner.runDue()
        guard case .failed(let reason, _)? = outcome.first else {
            Issue.record("Expected a failed Run, got \(outcome)")
            return
        }
        #expect(reason.contains("cap"))
        #expect(try posts(setup.source).isEmpty)
    }

    @Test func aRunWhoseModelReportsMoreThanTheCapFails() async throws {
        let setup = try setUp(workflow: brief(connectors: []), contextCap: 1_000)
        setup.gemini.script(.text("Too big."), usage: ScriptedUsage(input: 5_000))
        setup.clock.set(at(2, 8))
        guard case .failed? = await setup.runner.runDue().first else {
            Issue.record("Expected a failed Run")
            return
        }
        #expect(try posts(setup.source).isEmpty)
    }

    @Test func failedRunsRetryWithBackoffAndTheLastFailurePostsANotice() async throws {
        let setup = try setUp(
            workflow: brief(connectors: []), retryPolicy: WorkflowRetryPolicy(delays: [60]))
        setup.gemini.script(.failure("500 internal"), .failure("500 internal"))
        setup.clock.set(at(2, 8))
        let first = await setup.runner.runDue()
        #expect(first == [.failed(reason: "500 internal", retryAt: at(2, 8, 1))])
        #expect(try posts(setup.source).isEmpty)

        // Not before the retry time.
        setup.clock.set(at(2, 8, 0).addingTimeInterval(30))
        #expect(await setup.runner.runDue().isEmpty)

        setup.clock.set(at(2, 8, 1))
        let second = await setup.runner.runDue()
        let notice = try #require(try posts(setup.source).first)
        #expect(second == [.gaveUp(notice.id)])
        #expect(notice.post?.isFailure == true)
        #expect(notice.post?.workflowID == "brief")
        #expect(notice.text.contains("Morning brief"))
        #expect(ChatTimeline(try setup.source.newest(200)).needsYouPosts.map(\.id) == [notice.id])
    }
}
