import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WorkflowReviewTests {
    @Test(arguments: [false, true]) func routingCallsBelongToTheirRunAndKeepFailureContentPrivate(fails: Bool) async throws {
        let helper = WorkflowRunnerTests()
        let setup = try helper.setUp(workflow: helper.brief(connectors: []))
        let activity = try ActivityStore.open(at: nil, device: helper.mac)
        if fails { setup.router.scriptFailure(Decision1Error.httpError(statusCode: 500, body: "private routing content")) }
        setup.gemini.script(.text("Done"))
        setup.clock.set(helper.at(2, 8))
        let runner = WorkflowRunner(.init(source: setup.source, cloud: setup.cloud, providers: .scripted([setup.gemini]), router: setup.router, activity: activity, calendar: helper.calendar, clock: setup.clock.read))
        _ = await runner.runDue()
        let post = try #require(try helper.posts(setup.source).first)
        let routing = try #require(try activity.calls(forRun: post.id.description).first { $0.kind == .routing })
        #expect(routing.source == .routing)
        #expect(routing.estimatedCostUSD == 0)
        #expect(routing.latencyMs >= 0)
        #expect(routing.outcome.isFailure == fails)
        #expect(!String(describing: routing).contains("private routing content"))
    }
    @Test func aQuotaStopMissesDueRunsAcrossReopenAndRecovery() async throws {
        let helper = WorkflowRunnerTests()
        let setup = try helper.setUp(workflow: helper.brief(pinned: .lite, connectors: []))
        setup.clock.set(helper.at(2, 8))
        setup.gemini.script(.failure("402 quota exhausted"))
        _ = await setup.runner.runDue()
        #expect(try helper.posts(setup.source).filter { $0.post?.noticeKind == .spendCapReached }.count == 1)

        // Restarting the runner must retain the stop and settle tomorrow as missed without another model Call.
        let reopened = WorkflowRunner(.init(source: setup.source, cloud: setup.cloud, providers: .scripted([setup.gemini]), calendar: helper.calendar, clock: setup.clock.read))
        setup.clock.set(helper.at(3, 8))
        _ = await reopened.runDue()
        #expect(setup.gemini.requests.count == 1)
        #expect(try await WorkflowClaimManager(cloud: setup.cloud).fetch(workflowID: "brief")?.missed == true)
        #expect(!ChatTimeline(try setup.source.newest(200)).entries.contains { $0.kind == .aiStudioStopped || $0.kind == .aiStudioResumed })

        // Gemini recovers after another due time while the runner is asleep. That due time stays missed.
        setup.clock.set(helper.at(4, 9))
        SpendMonitor(source: setup.source, activity: nil, clock: setup.clock.read).recordGeminiSuccess()
        _ = await reopened.runDue()
        #expect(setup.gemini.requests.count == 1)
        setup.clock.set(helper.at(5, 8))
        setup.gemini.script(.text("Back to the brief"))
        _ = await reopened.runDue()
        let post = try #require(try helper.posts(setup.source).first { $0.post?.workflowID == "brief" })
        #expect(post.text == "Back to the brief")
        #expect(post.post?.coveredDueTimes == nil)
        #expect(try helper.posts(setup.source).filter { $0.post?.isFailure == true }.isEmpty)
    }

    @Test func aRateLimitThatPersistsAcrossBackoffStopsWorkflowCalls() async throws {
        let helper = WorkflowRunnerTests()
        let setup = try helper.setUp(workflow: helper.brief(pinned: .lite, connectors: []), retryPolicy: WorkflowRetryPolicy(delays: [60]))
        setup.clock.set(helper.at(2, 8))
        setup.gemini.script(.failure("429 too many requests"), .failure("429 too many requests"))
        _ = await setup.runner.runDue()
        #expect(try helper.posts(setup.source).isEmpty)
        setup.clock.set(helper.at(2, 8, 1))
        _ = await setup.runner.runDue()
        #expect(try helper.posts(setup.source).filter { $0.post?.noticeKind == .spendCapReached }.count == 1)
        #expect(try helper.posts(setup.source).filter { $0.post?.workflowID == "brief" }.isEmpty)
        setup.clock.set(helper.at(3, 8))
        _ = await setup.runner.runDue()
        #expect(setup.gemini.requests.count == 2)
    }

    @Test func aRoutingQuotaStopDoesNotFallThroughToAnotherGeminiCall() async throws {
        let helper = WorkflowRunnerTests()
        let setup = try helper.setUp(workflow: helper.brief(connectors: []))
        setup.clock.set(helper.at(2, 8))
        setup.router.scriptFailure(Decision1Error.httpError(statusCode: 402, body: "quota exhausted"))
        _ = await setup.runner.runDue()
        #expect(setup.gemini.requests.isEmpty)
        #expect(try helper.posts(setup.source).filter { $0.post?.noticeKind == .spendCapReached }.count == 1)
    }

}
