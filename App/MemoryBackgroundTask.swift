import Foundation
import ZweiMemory

#if os(iOS)
    import BackgroundTasks
#endif

/// Schedules and handles the iPhone's `BGProcessingTask` for the memory Writer (not before 10 minutes after leaving
/// the app; design note 0003 §2.5).
enum MemoryBackgroundTask {
    static let identifier = "com.tejaskale.zwei.memory-writer"
    /// Earliest allowed start after leaving the app: 10 minutes.
    static let minimumDelay: TimeInterval = WriterTriggerPolicy.defaultQuietInterval

    #if os(iOS)
        private final class TaskBox: @unchecked Sendable {
            let task: BGProcessingTask
            init(_ task: BGProcessingTask) { self.task = task }
        }
    #endif

    /// Registers the background processing task handler once on iOS launch.
    static func register(handler: @escaping @Sendable () async -> Bool) {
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

    /// Schedules a `BGProcessingTask` requiring network connectivity, not before `earliestDelay` (at least 10 minutes).
    static func schedule(earliestDelay: TimeInterval = minimumDelay) {
        #if os(iOS)
            let request = BGProcessingTaskRequest(identifier: identifier)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            request.earliestBeginDate = Date(timeIntervalSinceNow: max(minimumDelay, earliestDelay))
            BGTaskScheduler.shared.submitTaskRequest(request) { _ in }
        #endif
    }
}
