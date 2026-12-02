import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct WorkflowManagementTests {
    @Test func changedWatchFilterCannotBeSavedWithMissingOrStalePreview() throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("phone"))
        let original = WatchSpec(service: "gmail", sentence: "Mail from Anna", filter: "from:anna")
        var workflow = Workflow(id: "mail", name: "Anna", prompt: "Summarise the email", watch: original)
        try WorkflowManagement.save(workflow, in: source, previewedWatch: original)
        workflow.watch = WatchSpec(service: "gmail", sentence: "Mail from Ben", filter: "from:ben")
        #expect(throws: (any Error).self) { try WorkflowManagement.save(workflow, in: source) }
        #expect(throws: (any Error).self) {
            try WorkflowManagement.save(workflow, in: source, previewedWatch: original)
        }
        #expect(try WorkflowTools.catalog(source).workflow(id: "mail")?.watch?.filter == "from:anna")
        try WorkflowManagement.save(workflow, in: source, previewedWatch: workflow.watch)
        #expect(try WorkflowTools.catalog(source).workflow(id: "mail")?.watch?.filter == "from:ben")
        // Pausing an unchanged Watch doesn't need another network preview.
        try WorkflowManagement.setPaused(true, id: "mail", in: source)
        #expect(try WorkflowTools.catalog(source).workflow(id: "mail")?.isPaused == true)
    }

    @Test func settingsCanPauseEditAndDeleteAWorkflowOnBothDevices() throws {
        let mac = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let phone = try SourceStore.open(at: nil, device: DeviceID("phone"))
        var brief = Workflow(id: "brief", name: "Morning brief", prompt: "Summarise my mail",
                             schedule: WorkflowSchedule(hour: 8, minute: 0), connectors: ["gmail"])
        try WorkflowManagement.save(brief, in: mac)
        let activated = try #require(WorkflowTools.catalog(mac).workflow(id: "brief")?.activeSince)
        try WorkflowManagement.setPaused(true, id: "brief", in: mac)
        for entry in try mac.newest(100) { try phone.insert(entry) }
        #expect(try WorkflowTools.catalog(phone).workflow(id: "brief")?.isPaused == true)
        brief = try #require(WorkflowTools.catalog(phone).workflow(id: "brief"))
        brief.prompt = "Summarise unread mail from Anna"
        brief.schedule = WorkflowSchedule(hour: 9, minute: 30)
        try WorkflowManagement.save(brief, in: phone)
        for entry in try phone.newest(100) { try mac.insert(entry) }
        let edited = try #require(WorkflowTools.catalog(mac).workflow(id: "brief"))
        #expect(edited.prompt == "Summarise unread mail from Anna")
        #expect(edited.schedule == WorkflowSchedule(hour: 9, minute: 30))
        #expect(edited.activeSince == activated)
        try WorkflowManagement.delete(id: "brief", in: phone)
        for entry in try phone.newest(100) { try mac.insert(entry) }
        #expect(try WorkflowTools.catalog(mac).workflows.isEmpty)
        #expect(try WorkflowTools.catalog(mac).openDrafts.isEmpty)
    }

    @Test func recentRunsIncludePostsAndCallsFromQuietOrUnfinishedRuns() throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let activity = try ActivityStore.open(at: nil, device: DeviceID("mac"))
        let first = Date(timeIntervalSince1970: 1_000)
        let posted = try source.append(NewEntry(kind: .post, text: "Anna wrote",
            post: PostPayload(workflowID: "brief", workflowName: "Brief", runID: "posted")))
        try activity.record(ActivityCall(startedAt: first, device: DeviceID("mac"), kind: .gemini(brain: .lite),
            source: .workflow(id: "brief", name: "Brief"), reference: .run("quiet")))
        try activity.record(ActivityCall(startedAt: first.addingTimeInterval(10), device: DeviceID("mac"),
            kind: .gemini(brain: .hydrogen), source: .workflow(id: "other", name: "Other"), reference: .run("other")))
        let runs = try WorkflowManagement.recentRuns(id: "brief", in: source, activity: activity)
        #expect(runs.map(\.id) == ["posted", "quiet"])
        #expect(runs.first?.post?.id == posted.id)
        #expect(runs.last?.status == "No Post")
        #expect(try WorkflowManagement.recentRuns(id: "brief", in: source, activity: activity, limit: 1).count == 1)
    }
}
