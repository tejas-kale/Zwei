import Foundation
import Testing
import ZweiDomain

@Suite struct WatchWorkflowTests {
    @Test func invalidStoredWorkflowWithoutTriggerIsRejected() {
        let invalid = Data("""
            {"id":"w","name":"Broken","prompt":"p","connectors":[],"isPaused":false}
            """.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Workflow.self, from: invalid) }
    }

    @Test func workflowStoresExactlyOneTrigger() throws {
        let watch = WatchSpec(service: "gmail", sentence: "Emails from Anna to me", filter: "from:anna to:me")
        var workflow = Workflow(name: "Anna", prompt: "Tell me", watch: watch)
        #expect(workflow.watch == watch)
        #expect(workflow.schedule == nil)
        workflow.schedule = WorkflowSchedule(hour: 8, minute: 0)
        #expect(workflow.watch == nil)
        #expect(workflow.schedule == WorkflowSchedule(hour: 8, minute: 0))
        let restored = try JSONDecoder().decode(Workflow.self, from: JSONEncoder().encode(workflow))
        #expect(restored == workflow)
    }
}
