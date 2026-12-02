import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WatchReviewTests {
    @Test func aFinalFailedBatchPostsOnceAndSettlesItsHandledVersions() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", pinnedBrain: .lite, watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "cursor"])!)
        }
        let poller = WatchPoller(github: github)
        let item = try #require(try await poller.poll(workflow.watch!, cursor: nil).items.first)
        let version = ItemContent.make(service: item.service, serviceID: item.serviceID, fullText: item.fullText, url: item.url).versionID.rawValue
        let expectedID = WorkflowRunner.postID(workflowID: "watch", batch: [WatchHandled(key: "github:1", version: version)])
        let model = ScriptedProvider.gemini()
        model.script(.failure("500 internal"))
        let cloud = InMemoryMemoryCloudDatabase()
        let runner = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([model]), retryPolicy: WorkflowRetryPolicy(delays: []), clock: { clock.withLock { $0 } }, watchPoller: poller))
        _ = await runner.pollWatches()
        let notice = try #require(try source.entries(ofKinds: [.post]).first)
        #expect(notice.id == expectedID)
        #expect(notice.post?.runID == expectedID.description)
        #expect(notice.post?.isFailure == true)
        let claim = try #require(try await WorkflowClaimManager(cloud: cloud).fetch(workflowID: "watch"))
        #expect(claim.watchPending == nil)
        #expect(claim.watchState?.handled == [WatchHandled(key: "github:1", version: version)])
        clock.withLock { $0 = $0.addingTimeInterval(300) }
        _ = await runner.pollWatches()
        #expect(model.requests.count == 1)
        #expect(try source.entries(ofKinds: [.post]).count == 1)
    }
    @Test func aWatchMatchedDuringAStopIsMissedAndDoesNotCatchUpAfterRecovery() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", pinnedBrain: .lite, watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "cursor"])!)
        }
        let model = ScriptedProvider.gemini()
        let cloud = InMemoryMemoryCloudDatabase()
        let monitor = SpendMonitor(source: source, activity: nil)
        monitor.recordAIStudioStop(detail: "402", kind: .quotaExhausted)
        let runner = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([model]), clock: { clock.withLock { $0 } }, watchPoller: WatchPoller(github: github)))
        #expect(await runner.pollWatches() == [.missed])
        #expect(model.requests.isEmpty)
        monitor.recordGeminiSuccess()
        clock.withLock { $0 = $0.addingTimeInterval(300) }
        _ = await runner.pollWatches()
        #expect(model.requests.isEmpty)
        #expect(try source.entries(ofKinds: [.post]).filter { $0.post?.workflowID == "watch" }.isEmpty)
    }

}
