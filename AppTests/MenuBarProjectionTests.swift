import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

@MainActor @Suite struct MenuBarProjectionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func needsYouMatchesTheBadgeAndCanJumpOutsideTheLoadedChat() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let openPost = entry(.post, minutesAgo: 300, text: "Morning brief\nSecond line", post: PostPayload())
        let openProposal = entry(.proposal, minutesAgo: 120, text: "Proposal: Reply to Rina\nWrite details")
        let acknowledged = entry(.post, minutesAgo: 90, post: PostPayload())
        let replaced = entry(.post, minutesAgo: 65, post: PostPayload(workflowID: "brief"))
        let cancelled = entry(.proposal, minutesAgo: 60)
        let quietPost = entry(.post, minutesAgo: 30, post: PostPayload(needsAttention: false))
        let veryLongTitle = String(repeating: "a", count: 60)
        let extraPosts = [5, 10, 15, 20, 25].map {
            entry(.post, minutesAgo: $0, text: veryLongTitle,
                  post: PostPayload(workflowID: "brief", supersedes: [replaced.id]))
        }
        let ignored = [
            acknowledged, replaced, cancelled, quietPost,
            entry(.reaction, minutesAgo: 3, text: "👍", target: acknowledged.id),
            entry(.proposalCancel, minutesAgo: 2, target: cancelled.id)
        ]
        for item in [openPost, openProposal] + extraPosts + ignored {
            try source.insert(item)
        }
        for _ in 0..<AppModel.pageSize {
            try source.append(NewEntry(kind: .message, text: "Newer Chat message"))
        }

        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(), alertDelivery: .silent)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]))
        })

        let menu = model.menuNeedsYou
        #expect(menu.items.map(\.entryID) == extraPosts.map(\.id) + [openProposal.id, openPost.id])
        #expect(menu.visibleItems.map(\.entryID) == extraPosts.map(\.id))
        #expect(menu.moreCount == 2)
        #expect(model.needsYouCount == 7)
        #expect(menu.items.first?.label(at: now) == "Post: \(String(veryLongTitle.prefix(55)))… · 5m")
        #expect(menu.items[5].label(at: now) == "Proposal: Reply to Rina · 2h")
        #expect(menu.items[6].label(at: now) == "Post: Morning brief · 5h")
        #expect(!model.window.contains { $0.id == openPost.id })
        model.jump(to: openPost.id)
        #expect(model.jumpRequest?.entryID == openPost.id)
        #expect(model.window.contains { $0.id == openPost.id })
    }

    @Test func needsYouHasNoOverflowAtFiveOrBelow() {
        let posts = (1...5).map { entry(.post, minutesAgo: Double($0)) }
        for count in 0...5 {
            let menu = MenuBarProjection.NeedsYou(posts: Array(posts.prefix(count)), openProposals: [])
            #expect(menu.visibleItems.count == count)
            #expect(menu.moreCount == 0)
        }
        let oldPost = MenuBarProjection.NeedsYouItem(entry(.post, minutesAgo: 3 * 1440, text: "Old Post"))
        #expect(oldPost.label(at: now) == "Post: Old Post · 3d")
    }

    @Test func workflowActivityPrefersRunningThenTheLatestUnacknowledgedFailure() {
        let scheduled = scheduledWorkflow()
        let watch = watchWorkflow()
        let failure = entry(.post, minutesAgo: 30, post: PostPayload(workflowID: watch.id, isFailure: true))
        let run = WorkflowRunStatus(id: scheduled.id, name: scheduled.name, phase: .running)
        let next = nextScheduled(scheduled)

        #expect(activity([scheduled, watch], entries: [failure], runs: [run]) == .running(name: scheduled.name))
        #expect(activity([scheduled, watch], entries: [failure]) == .failed(name: watch.name, entryID: failure.id))
        #expect(activity([scheduled, watch], entries: [failure], hasNewerRun: true) == next)

        let acknowledged = entry(.postAcknowledge, minutesAgo: 5, target: failure.id)
        #expect(activity([scheduled, watch], entries: [failure, acknowledged]) == next)

        let success = entry(.post, minutesAgo: 4, post: PostPayload(workflowID: scheduled.id))
        #expect(activity([scheduled, watch], entries: [failure, success]) == next)
        #expect(activity([], entries: [failure]) == nil)
    }

    @Test func workflowActivitySelectsTheEarliestActiveScheduleOrCountsWatches() {
        let late = scheduledWorkflow()
        let early = Workflow(id: "early", name: "Early", prompt: "Check", schedule: .init(hour: 1, minute: 0))
        var paused = early
        paused.isPaused = true
        let watch = watchWorkflow()
        let otherWatch = watchWorkflow(id: "other-watch")

        #expect(activity([late, early, watch]) == nextScheduled(early))
        #expect(activity([late, paused, watch]) == nextScheduled(late))
        #expect(activity([paused, watch, otherWatch]) == .watching(count: 2))
        #expect(activity([paused]) == nil)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func scheduledWorkflow() -> Workflow {
        Workflow(id: "brief", name: "Morning brief", prompt: "Check", schedule: .init(hour: 8, minute: 0))
    }

    private func watchWorkflow(id: String = "watch") -> Workflow {
        Workflow(id: id, name: "Watch email", prompt: "Check",
                 watch: WatchSpec(service: "gmail", sentence: "New email", filter: "is:unread"))
    }

    private func nextScheduled(_ workflow: Workflow) -> MenuBarProjection.WorkflowActivity? {
        workflow.schedule?.nextDue(after: now, calendar: calendar).map { .next(name: workflow.name, date: $0) }
    }

    private func activity(
        _ workflows: [Workflow], entries: [SourceEntry] = [], runs: [WorkflowRunStatus] = [], hasNewerRun: Bool = false
    ) -> MenuBarProjection.WorkflowActivity? {
        MenuBarProjection.workflowActivity(
            workflows: workflows, runs: runs,
            latestRunPosts: MenuBarProjection.RunPost.latestByWorkflow(in: ChatTimeline(entries)),
            now: now, calendar: calendar, hasNewerRun: { _ in hasNewerRun })
    }

    private func entry(
        _ kind: EntryKind, minutesAgo: Double, text: String = "", post: PostPayload? = nil, target: EntryID? = nil
    ) -> SourceEntry {
        SourceEntry(kind: kind, writtenAt: now.addingTimeInterval(-minutesAgo * 60), device: DeviceID("mac"),
                    target: target, text: text, post: post)
    }
}
