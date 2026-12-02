import Testing
import ZweiDomain
import ZweiEngine

@Suite struct WatchPostIDTests {
    @Test func sameBatchHasSamePostAcrossDevicesRegardlessOfOrder() {
        let a = WatchHandled(key: "gmail:a", version: "1")
        let b = WatchHandled(key: "gmail:b", version: "2")
        let id = WorkflowRunner.postID(workflowID: "w", batch: [a, b])
        #expect(id == WorkflowRunner.postID(workflowID: "w", batch: [b, a]))
        #expect(id != WorkflowRunner.postID(workflowID: "other", batch: [a, b]))
        #expect(id != WorkflowRunner.postID(workflowID: "w", batch: [a]))
        #expect(id != WorkflowRunner.postID(workflowID: "w", batch: [a, WatchHandled(key: "gmail:b", version: "3")]))
    }
}
