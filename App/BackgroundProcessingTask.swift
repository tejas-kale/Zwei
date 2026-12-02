import Foundation
import ZweiMemory

#if os(iOS)
    import BackgroundTasks
#endif

/// One of the iPhone's `BGProcessingTask`s. Both need the network and share one setup (`AppModel.BackgroundSetup`):
/// the memory Writer's (not before 10 minutes after leaving the app; §2.5) and the Workflows' (not before the next
/// due time; §5.12).
struct BackgroundProcessingTask: Sendable {
    let identifier: String
    /// Earliest allowed start after scheduling.
    let minimumDelay: TimeInterval

    /// The memory Writer: not before 10 minutes after leaving the app.
    static let memoryWriter = BackgroundProcessingTask(
        identifier: "com.tejaskale.zwei.memory-writer", minimumDelay: WriterTriggerPolicy.defaultQuietInterval)
    /// Overdue Workflow Runs: not before the next due time.
    static let workflows = BackgroundProcessingTask(identifier: "com.tejaskale.zwei.workflows", minimumDelay: 60)

    #if os(iOS)
        private final class TaskBox: @unchecked Sendable {
            let task: BGProcessingTask
            init(_ task: BGProcessingTask) { self.task = task }
        }
    #endif

    /// Registers the handler once on iOS launch.
    func register(handler: @escaping @Sendable () async -> Bool) {
        #if os(iOS)
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
                guard let processingTask = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let box = TaskBox(processingTask)
                let work = Task {
                    let succeeded = await handler()
                    box.task.setTaskCompleted(success: succeeded)
                }
                processingTask.expirationHandler = {
                    work.cancel()
                }
            }
        #endif
    }

    /// Schedules the task, requiring network connectivity, not before `earliestDelay` (at least `minimumDelay`).
    func schedule(earliestDelay: TimeInterval = 0) {
        #if os(iOS)
            let request = BGProcessingTaskRequest(identifier: identifier)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            request.earliestBeginDate = Date(timeIntervalSinceNow: max(minimumDelay, earliestDelay))
            BGTaskScheduler.shared.submitTaskRequest(request) { _ in }
        #endif
    }

    /// Schedules the task for `date` ("not before" it), or cancels it when there is nothing due.
    func schedule(notBefore date: Date?) {
        #if os(iOS)
            guard let date else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
                return
            }
            schedule(earliestDelay: date.timeIntervalSinceNow)
        #endif
    }
}
