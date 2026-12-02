import Foundation
import Testing
import Synchronization
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WatchRunnerTests {
    @Test func successfulAndFailedPollsAppearInActivityWithoutFilterContent() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let success = Mutex(true)
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let ok = success.withLock { $0 }
            return (Data((ok ? "[]" : "{}").utf8), HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 500, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let activity = try ActivityStore.open(at: nil, device: DeviceID("mac"))
        let runner = WorkflowRunner(.init(source: source, cloud: InMemoryMemoryCloudDatabase(), providers: .scripted([ScriptedProvider.gemini()]), activity: activity, clock: { clock.withLock { $0 } }, watchPoller: WatchPoller(github: github)))
        await runner.pollWatches()
        success.withLock { $0 = false }
        clock.withLock { $0 = $0.addingTimeInterval(300) }
        await runner.pollWatches()
        let calls = try activity.calls().filter { $0.reference == .watch("watch") }
        #expect(calls.count == 2)
        #expect(calls.filter { $0.outcome.isFailure }.count == 1)
        #expect(calls.allSatisfy { $0.kind == .connector(service: "github", operation: "poll") })
    }

    @Test func aNewItemVersionFiresAgainButTheSameVersionDoesNot() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let updated = Mutex("2026-01-01T00:00:00Z")
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let version = updated.withLock { $0 }
            let json = """
                [{"id":"1","reason":"mention","unread":true,"updated_at":"\(version)","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]
                """
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let model = ScriptedProvider.gemini()
        model.script(.text("First"), .text("Updated"))
        let runner = WorkflowRunner(.init(source: source, cloud: InMemoryMemoryCloudDatabase(), providers: .scripted([model]), clock: { clock.withLock { $0 } }, watchPoller: WatchPoller(github: github)))
        await runner.pollWatches()
        clock.withLock { $0 = $0.addingTimeInterval(300) }
        await runner.pollWatches()
        #expect(try source.entries(ofKinds: [.post]).count == 1)
        updated.withLock { $0 = "2026-01-02T00:00:00Z" }
        clock.withLock { $0 = $0.addingTimeInterval(300) }
        await runner.pollWatches()
        #expect(try source.entries(ofKinds: [.post]).map(\.text) == ["First", "Updated"])
    }

    @Test func failedRunRetriesTheSameBatchWithoutAdvancingCursor() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let requests = Mutex(0)
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            requests.withLock { $0 += 1 }
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let model = ScriptedProvider.gemini()
        model.script(.failure("500 internal"), .text("Reviewed"))
        let cloud = InMemoryMemoryCloudDatabase()
        let runner = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([model]), retryPolicy: WorkflowRetryPolicy(delays: [60]), clock: { clock.withLock { $0 } }, watchPoller: WatchPoller(github: github)))
        await runner.pollWatches()
        let failed = try await WorkflowClaimManager(cloud: cloud).fetch(workflowID: "watch")
        #expect(failed?.watchState == nil)
        #expect(failed?.watchPending?.items.count == 1)
        clock.withLock { $0 = $0.addingTimeInterval(60) }
        await runner.pollWatches()
        #expect(requests.withLock { $0 } == 1)
        let finished = try await WorkflowClaimManager(cloud: cloud).fetch(workflowID: "watch")
        #expect(finished?.watchPending == nil)
        #expect(finished?.watchState?.handled.count == 1)
    }

    @Test func aPreviouslyPostedBatchIsSettledWithoutRunningAgain() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let item = ItemDraft(service: .github, kind: .notification, serviceID: "1", title: "Review", subtitle: "owner/repo", fullText: "Review\nowner/repo\nmention\nIssue\n2026-01-01T00:00:00Z", url: URL(string: "https://github.com/owner/repo"))
        let version = ItemContent.make(service: item.service, serviceID: item.serviceID, fullText: item.fullText, url: item.url).versionID.rawValue
        let postID = WorkflowRunner.postID(workflowID: "watch", batch: [WatchHandled(key: "github:1", version: version)])
        try source.append(NewEntry(kind: .post, text: "Already posted", id: postID))
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let model = ScriptedProvider.gemini()
        let cloud = InMemoryMemoryCloudDatabase()
        let runner = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([model]), watchPoller: WatchPoller(github: github)))
        await runner.pollWatches()
        #expect(model.requests.isEmpty)
        #expect(try await WorkflowClaimManager(cloud: cloud).fetch(workflowID: "watch")?.watchState?.handled.count == 1)
    }

    @Test func phoneChecksOnlyWhenMacPollIsStale() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let requests = Mutex(0)
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            requests.withLock { $0 += 1 }
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let cloud = InMemoryMemoryCloudDatabase()
        let poller = WatchPoller(github: github)
        let mac = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([ScriptedProvider.gemini()]), clock: { clock.withLock { $0 } }, watchPoller: poller, watchDevice: .mac))
        let phone = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([ScriptedProvider.gemini()]), clock: { clock.withLock { $0 } }, watchPoller: poller, watchDevice: .iPhone))
        await mac.pollWatches()
        clock.withLock { $0 = $0.addingTimeInterval(60) }
        await phone.pollWatches()
        #expect(requests.withLock { $0 } == 1)
        clock.withLock { $0 = $0.addingTimeInterval(301) }
        await phone.pollWatches()
        #expect(requests.withLock { $0 } == 2)
    }

    @Test func changingAWatchFilterStartsFreshProgress() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", connectors: ["github"], watch: WatchSpec(service: "github", sentence: "Unread", filter: "all:false"))
        func save(_ workflow: Workflow) throws {
            let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
            try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        }
        try save(workflow)
        let requests = Mutex<[String?]>([])
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            requests.withLock { $0.append(request.value(forHTTPHeaderField: "If-Modified-Since")) }
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let runner = WorkflowRunner(.init(source: source, cloud: InMemoryMemoryCloudDatabase(), providers: .scripted([ScriptedProvider.gemini()]), clock: { clock.withLock { $0 } }, watchPoller: WatchPoller(github: github)))
        await runner.pollWatches()
        workflow.watch = WatchSpec(service: "github", sentence: "All", filter: "all:true")
        try save(workflow)
        clock.withLock { $0 = $0.addingTimeInterval(301) }
        await runner.pollWatches()
        #expect(requests.withLock { $0 } == [nil, nil])
    }

    @Test func aPollBatchesMatchesIntoOneRunAndSettlesTheirVersions() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let workflow = Workflow(id: "watch", name: "Notifications", prompt: "Summarise", connectors: ["github"], watch: WatchSpec(service: "github", sentence: "Notifications", filter: "all:false"))
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: "draft", workflow: WorkflowDraftPayload(workflow: workflow)))
        try source.append(NewEntry(kind: .workflowConfirm, target: draft.id, text: "Confirmed"))
        let github = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let json = #"[{"id":"1","reason":"mention","unread":true,"updated_at":"2026-01-01T00:00:00Z","subject":{"title":"Review","type":"Issue","url":null},"repository":{"full_name":"owner/repo","html_url":"https://github.com/owner/repo"}}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "Tue, 02 Dec 2025 00:00:00 GMT"])!)
        }
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Please review."))
        let cloud = InMemoryMemoryCloudDatabase()
        let runner = WorkflowRunner(.init(source: source, cloud: cloud, providers: .scripted([gemini]), watchPoller: WatchPoller(github: github)))
        let outcomes = await runner.pollWatches()
        #expect(outcomes.count == 1)
        #expect(try source.entries(ofKinds: [.post]).first?.text == "Please review.")
        let claim = try await WorkflowClaimManager(cloud: cloud).fetch(workflowID: "watch")
        #expect(claim?.watchState?.cursor == "Tue, 02 Dec 2025 00:00:00 GMT")
        #expect(claim?.watchState?.handled.count == 1)
    }
}
