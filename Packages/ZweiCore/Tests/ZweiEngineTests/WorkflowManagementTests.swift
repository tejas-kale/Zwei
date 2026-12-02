import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct WorkflowManagementTests {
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
}
