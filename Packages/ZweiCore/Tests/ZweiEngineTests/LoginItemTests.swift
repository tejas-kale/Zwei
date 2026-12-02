import Synchronization
import Testing
import ZweiEngine

@Suite struct LoginItemTests {
    final class FakeLoginItem: LoginItemService, Sendable {
        let state = Mutex<(status: LoginItemStatus, calls: [String])>((.notRegistered, []))
        var status: LoginItemStatus { state.withLock { $0.status } }
        var calls: [String] { state.withLock { $0.calls } }
        func register() throws { state.withLock { $0 = (.enabled, $0.calls + ["register"]) } }
        func unregister() throws { state.withLock { $0 = (.notRegistered, $0.calls + ["unregister"]) } }
    }

    @Test func theMacRegistersWithTheFirstWorkflowAndUnregistersWhenNoneAreLeft() throws {
        let item = FakeLoginItem()
        #expect(try LoginItemReconciler.reconcile(item, workflowCount: 0) == .notRegistered)
        #expect(item.calls.isEmpty)

        #expect(try LoginItemReconciler.reconcile(item, workflowCount: 1) == .enabled)
        #expect(try LoginItemReconciler.reconcile(item, workflowCount: 2) == .enabled)
        #expect(item.calls == ["register"])

        #expect(try LoginItemReconciler.reconcile(item, workflowCount: 0) == .notRegistered)
        #expect(item.calls == ["register", "unregister"])
    }

    @Test func aLoginItemAwaitingApprovalIsLeftForTheUser() throws {
        let item = FakeLoginItem()
        item.state.withLock { $0.status = .requiresApproval }
        #expect(try LoginItemReconciler.reconcile(item, workflowCount: 1) == .requiresApproval)
        #expect(item.calls.isEmpty)
        #expect(LoginItemStatus.requiresApproval.summary.contains("Login Items"))
    }
}
