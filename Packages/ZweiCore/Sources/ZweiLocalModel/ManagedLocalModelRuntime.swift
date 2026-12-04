import Foundation

extension LocalModelManager {
    /// `runtime` (this manager's loader) as Private Turns use it: each call first waits for the model to load, through
    /// ``prepareForCall()``, so a send during warm-up waits and a send after the idle unload reloads silently; the
    /// idle countdown starts again when the call ends. A load failure fails the call with a reason that points to
    /// Settings.
    public nonisolated func runtime(_ runtime: any LocalModelRuntime) -> any LocalModelRuntime {
        ManagedLocalModelRuntime(manager: self, runtime: runtime)
    }
}

private struct ManagedLocalModelRuntime: LocalModelRuntime {
    let manager: LocalModelManager
    let runtime: any LocalModelRuntime

    func load() async throws { try await manager.load() }

    func unload() async { await manager.unload() }

    func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error> {
        let manager = manager
        let runtime = runtime
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await manager.prepareForCall()
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                let failure: (any Error)?
                do {
                    for try await event in runtime.generate(prompt) { continuation.yield(event) }
                    failure = nil
                } catch {
                    failure = error
                }
                await manager.callFinished()
                continuation.finish(throwing: failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
