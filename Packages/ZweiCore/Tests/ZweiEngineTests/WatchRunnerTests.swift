import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WatchRunnerTests {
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
