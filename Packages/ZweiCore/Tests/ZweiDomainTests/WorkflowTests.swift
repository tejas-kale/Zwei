import Foundation
import Testing
import ZweiDomain

@Suite struct WorkflowTests {
    let device = DeviceID("mac")
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    /// 1 December 2026 is a Tuesday.
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func morningBrief(days: Set<WorkflowSchedule.Weekday>? = nil) -> Workflow {
        Workflow(
            id: "brief", name: "Morning brief", prompt: "Summarise my inbox and today's calendar.",
            schedule: WorkflowSchedule(hour: 8, minute: 0, weekdays: days), connectors: ["gmail", "calendar"])
    }

    // MARK: Schedule

    @Test func aDailyScheduleIsDueAtItsLatestTimeNotAfterNow() {
        let schedule = WorkflowSchedule(hour: 8, minute: 0)
        #expect(schedule.latestDue(atOrBefore: at(2, 9), calendar: calendar) == at(2, 8))
        #expect(schedule.latestDue(atOrBefore: at(2, 7, 59), calendar: calendar) == at(1, 8))
        #expect(schedule.latestDue(atOrBefore: at(2, 8), calendar: calendar) == at(2, 8))
        #expect(schedule.nextDue(after: at(2, 8), calendar: calendar) == at(3, 8))
    }

    @Test func aWeekdayScheduleSkipsTheWeekend() {
        let schedule = WorkflowSchedule(hour: 8, minute: 0, weekdays: WorkflowSchedule.Weekday.workdays)
        // Sunday 6 December at noon: the latest weekday 08:00 was Friday 4 December.
        #expect(schedule.latestDue(atOrBefore: at(6, 12), calendar: calendar) == at(4, 8))
        #expect(schedule.nextDue(after: at(4, 8), calendar: calendar) == at(7, 8))
        #expect(schedule.summary == "Weekdays at 08:00")
        #expect(WorkflowSchedule(hour: 7, minute: 5).summary == "Every day at 07:05")
    }

    @Test func oneLateRunCoversEveryDueTimeMissedSinceTheLast() {
        let weekdays = WorkflowSchedule(hour: 8, minute: 0, weekdays: WorkflowSchedule.Weekday.workdays)
        // Last ran Thursday 3 December; asleep until Monday 7 December at 10:00: Friday and Monday were missed.
        #expect(weekdays.dueTimes(after: at(3, 8), through: at(7, 10), calendar: calendar) == [at(4, 8), at(7, 8)])
        #expect(weekdays.dueTimes(after: at(7, 8), through: at(7, 10), calendar: calendar).isEmpty)
        // A long sleep is counted in full, not just the last two weeks.
        let daily = WorkflowSchedule(hour: 8, minute: 0)
        let start = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 9))!
        #expect(daily.dueTimes(after: start, through: at(1, 9), calendar: calendar).count == 61)
    }

    // MARK: Catalog

    func entry(
        _ kind: EntryKind, _ date: Date, target: EntryID? = nil, workflow: WorkflowDraftPayload? = nil
    ) -> SourceEntry {
        SourceEntry(kind: kind, writtenAt: date, device: device, target: target, text: "", workflow: workflow)
    }

    @Test func aDraftedWorkflowExistsOnlyOnceConfirmed() {
        let draft = entry(.workflowDraft, at(1, 9), workflow: WorkflowDraftPayload(workflow: morningBrief()))

        let unconfirmed = WorkflowCatalog([draft])
        #expect(unconfirmed.workflows.isEmpty)
        #expect(unconfirmed.openDrafts.map(\.id) == [draft.id])

        let confirm = entry(.workflowConfirm, at(1, 9, 1), target: draft.id)
        let catalog = WorkflowCatalog([draft, confirm])
        #expect(catalog.workflows.map(\.name) == ["Morning brief"])
        #expect(catalog.workflows.first?.activeSince == at(1, 9, 1))
        #expect(catalog.openDrafts.isEmpty)
        #expect(catalog.isConfirmed(draft.id))
    }

    @Test func aLaterConfirmedDraftEditsOrDeletesTheWorkflow() {
        let first = entry(.workflowDraft, at(1, 9), workflow: WorkflowDraftPayload(workflow: morningBrief()))
        var edited = morningBrief()
        edited.schedule = WorkflowSchedule(hour: 7, minute: 30)
        let edit = entry(.workflowDraft, at(2, 9), workflow: WorkflowDraftPayload(workflow: edited))
        let deletion = entry(
            .workflowDraft, at(3, 9), workflow: WorkflowDraftPayload(workflow: morningBrief(), isDeletion: true))
        let entries = [
            first, entry(.workflowConfirm, at(1, 9, 1), target: first.id),
            edit, entry(.workflowConfirm, at(2, 9, 1), target: edit.id),
        ]

        let catalog = WorkflowCatalog(entries)
        #expect(catalog.workflows.map(\.schedule) == [WorkflowSchedule(hour: 7, minute: 30)])
        // Editing keeps when the Workflow first became active.
        #expect(catalog.workflows.first?.activeSince == at(1, 9, 1))

        let afterDeletion = WorkflowCatalog(entries + [deletion, entry(.workflowConfirm, at(3, 9, 1), target: deletion.id)])
        #expect(afterDeletion.workflows.isEmpty)
    }

    // MARK: Posts and acknowledgement

    func post(_ text: String, _ date: Date, workflow: String? = "brief", supersedes: [EntryID]? = nil, failed: Bool = false)
        -> SourceEntry
    {
        SourceEntry(
            kind: .post, writtenAt: date, device: device, text: text,
            post: PostPayload(
                workflowID: workflow, workflowName: workflow.map { _ in "Morning brief" }, isFailure: failed,
                supersedes: supersedes))
    }

    @Test func aPostIsAcknowledgedByAReactionOrARelatedMessage() {
        let monday = post("Monday brief", at(7, 8))
        let tuesday = post("Tuesday brief", at(8, 8))
        let reaction = SourceEntry(kind: .reaction, writtenAt: at(7, 9), device: device, target: monday.id, text: "👍")
        let related = entry(.postAcknowledge, at(8, 9), target: tuesday.id)

        let timeline = ChatTimeline([monday, reaction, tuesday, related], calendar: calendar)

        #expect(timeline.postState(for: monday.id) == .acknowledged)
        #expect(timeline.postState(for: tuesday.id) == .acknowledged)
        #expect(timeline.needsYouPosts.isEmpty)
        // The acknowledgement itself is not shown in the Chat.
        #expect(!timeline.entries.contains { $0.kind == .postAcknowledge })
    }

    @Test func aLaterPostSupersedesTheUnacknowledgedOnesItFoldsIn() {
        let monday = post("Monday brief", at(7, 8))
        let tuesday = post("Tuesday brief", at(8, 8), supersedes: [monday.id])

        let timeline = ChatTimeline([monday, tuesday], calendar: calendar)

        #expect(timeline.postState(for: monday.id) == .superseded(by: tuesday.id))
        #expect(timeline.postState(for: tuesday.id) == .unacknowledged)
        #expect(timeline.needsYouPosts.map(\.id) == [tuesday.id])
        #expect(timeline.unacknowledgedPosts(ofWorkflow: "brief").map(\.id) == [tuesday.id])
    }

    @Test func confirmingTheProposalAPostEndsWithAcknowledgesIt() {
        let brief = post("Two emails need replies.", at(7, 8))
        let proposal = SourceEntry(
            kind: .proposal, writtenAt: at(7, 8, 1), device: device, target: brief.id, text: "Archive 2 emails",
            proposal: ProposalPayload(writes: [], turnID: brief.id))
        let confirm = SourceEntry(
            kind: .proposalConfirm, writtenAt: at(7, 9), device: device, target: proposal.id, text: "Confirmed")

        #expect(ChatTimeline([brief, proposal], calendar: calendar).postState(for: brief.id) == .unacknowledged)
        #expect(ChatTimeline([brief, proposal, confirm], calendar: calendar).postState(for: brief.id) == .acknowledged)
    }

    @Test func failedRunsAndUnacknowledgedPostsJoinNeedsYou() {
        let failed = post("Morning brief: Run failed", at(7, 9), failed: true)
        let notice = post("Budget at 80%", at(7, 10), workflow: nil)
        let timeline = ChatTimeline([failed, notice], calendar: calendar)
        #expect(timeline.needsYouPosts.map(\.id) == [failed.id, notice.id])
    }
}
