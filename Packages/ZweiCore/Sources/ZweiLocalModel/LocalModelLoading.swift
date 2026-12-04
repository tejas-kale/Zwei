import Foundation
import Synchronization

/// The memory half of ``LocalModelManager``: puts the downloaded weights into memory and takes them out again, so
/// the model is in memory only while Private is in use. It moves the manager's state through
/// `downloaded → loading → loaded` and back, or to `failed(.loadFailed)`.
///
/// Loads and unloads reach the loader one at a time, in the order asked, so an abandoned load never frees a newer
/// one's weights. While a Private call runs the model stays loaded; an unload asked meanwhile waits for the last call.
@MainActor
final class LocalModelLoading {
    private let loader: (any LocalModelLoader)?
    private let clock: any Clock<Duration>
    private let idleTimeout: Duration
    private let unloadsInBackground: Bool
    /// The manager's state, read and written here for the memory half of its life.
    private let state: () -> LocalModelState
    private let setState: (LocalModelState) -> Void
    /// The downloaded weights' size, or `nil` when they aren't all on the device.
    private let installedBytes: () -> Int64?

    private var loadingTask: Task<Void, any Error>?
    /// Counts unloads, so a load that ends after an unload knows it was let go.
    private var unloadCount = 0
    /// The loader's loads and unloads run one after another, in the order asked.
    private var loaderQueue: Task<Void, Never>?
    /// Whether the loader may hold weights: a load was started and no unload has been queued since.
    private var weightsMayBeInMemory = false
    private var idleTimer: Task<Void, Never>?
    /// Private calls running now; the idle countdown starts when the last one ends.
    private var callsInFlight = 0
    /// Private was switched off during a call: the model is unloaded when the last call ends.
    private var unloadWhenCallsEnd = false

    /// Ends a load failure's error, so the failed reply says where to look.
    private nonisolated static let settingsPointer = ". Check the Local model in Settings."

    init(
        loader: (any LocalModelLoader)?, clock: any Clock<Duration>, idleTimeout: Duration, unloadsInBackground: Bool,
        state: @escaping () -> LocalModelState, setState: @escaping (LocalModelState) -> Void,
        installedBytes: @escaping () -> Int64?
    ) {
        self.loader = loader
        self.clock = clock
        self.idleTimeout = idleTimeout
        self.unloadsInBackground = unloadsInBackground
        self.state = state
        self.setState = setState
        self.installedBytes = installedBytes
    }

    /// See ``LocalModelManager/warmUp()``.
    func warmUp() {
        guard state().isModelAvailable else { return }
        _ = startLoading()
    }

    /// See ``LocalModelManager/load()``.
    func load() async throws {
        guard let task = startLoading() else { return }
        try await Self.value(of: task)
    }

    /// Starts a load (the state becomes `loading` at once), or returns the one under way; `nil` when loaded.
    private func startLoading() -> Task<Void, any Error>? {
        // Switched on again (or a call came in) before a deferred unload: keep the model.
        unloadWhenCallsEnd = false
        if case .loaded = state() { return nil }
        if let loadingTask { return loadingTask }
        guard let loader, let bytes = installedBytes() else {
            let failure = LocalModelFailure.loadFailed("its files are missing")
            setState(.failed(failure))
            return Task { throw LocalModelError(failure.message + Self.settingsPointer) }
        }
        setState(.loading(bytes: bytes))
        weightsMayBeInMemory = true
        let loading = enqueue { try await loader.load() }
        let unloads = unloadCount
        let task = Task {
            do {
                try await loading.value
            } catch {
                guard unloads == self.unloadCount else { throw Self.unloadedWhileLoading }
                self.loadingTask = nil
                self.weightsMayBeInMemory = false
                let failure = LocalModelFailure.loadFailed(LocalModelManager.describe(error))
                self.setState(.failed(failure))
                throw LocalModelError(failure.message + Self.settingsPointer)
            }
            // Unloaded meanwhile: the unload queued behind this load frees what it read in.
            guard unloads == self.unloadCount else { throw Self.unloadedWhileLoading }
            self.loadingTask = nil
            self.setState(.loaded(bytes: bytes))
            self.restartIdleTimer()
        }
        loadingTask = task
        return task
    }

    private nonisolated static var unloadedWhileLoading: LocalModelError {
        LocalModelError("The local model was unloaded before it finished loading.")
    }

    /// Runs `operation` on the loader after every load and unload queued before it.
    private func enqueue(_ operation: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        let previous = loaderQueue
        let task = Task {
            await previous?.value
            try await operation()
        }
        loaderQueue = Task { _ = try? await task.value }
        return task
    }

    /// See ``LocalModelManager/unload()``.
    func unload() async {
        guard callsInFlight == 0 else {
            unloadWhenCallsEnd = true
            return
        }
        idleTimer?.cancel()
        idleTimer = nil
        let abandonedLoad = loadingTask != nil
        loadingTask = nil
        unloadCount += 1
        guard weightsMayBeInMemory, let loader else { return }
        weightsMayBeInMemory = false
        setState(installedBytes().map { .downloaded(bytes: $0) } ?? .notDownloaded)
        let unloading = enqueue { await loader.unload() }
        // An abandoned load may go on reading for a while; its weights are freed when it ends, without waiting here.
        if !abandonedLoad { _ = try? await unloading.value }
    }

    /// See ``LocalModelManager/enteredBackground()``.
    func enteredBackground() async {
        guard unloadsInBackground else { return }
        await unload()
    }

    /// See ``LocalModelManager/prepareForCall()``.
    func prepareForCall() async throws {
        guard callsInFlight == 0 else {
            throw LocalModelError("The previous Private reply is still stopping. Try again in a moment.")
        }
        callsInFlight += 1
        idleTimer?.cancel()
        idleTimer = nil
        do {
            try await load()
            try Task.checkCancellation()
        } catch {
            callFinished()
            throw error
        }
    }

    /// See ``LocalModelManager/callFinished()``.
    func callFinished() {
        callsInFlight = max(0, callsInFlight - 1)
        if callsInFlight == 0, unloadWhenCallsEnd {
            unloadWhenCallsEnd = false
            Task { await unload() }
            return
        }
        restartIdleTimer()
    }

    private func restartIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
        guard callsInFlight == 0, case .loaded = state() else { return }
        let clock = clock
        let timeout = idleTimeout
        idleTimer = Task { [weak self] in
            do { try await clock.sleep(for: timeout) } catch { return }
            await self?.unloadWhenIdle()
        }
    }

    private func unloadWhenIdle() async {
        guard callsInFlight == 0 else { return }
        await unload()
    }

    /// Waits for `task`, but returns at once with `CancellationError` if the caller is cancelled (the task runs on).
    private nonisolated static func value(of task: Task<Void, any Error>) async throws {
        let waiter = Waiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiter.continuation.withLock { $0 = continuation }
                Task { waiter.resume(with: await task.result) }
                if Task.isCancelled { waiter.resume(with: .failure(CancellationError())) }
            }
        } onCancel: {
            waiter.resume(with: .failure(CancellationError()))
        }
    }

    /// Resumes a wait once, by whichever comes first: the task's end or the caller's cancellation.
    private final class Waiter: Sendable {
        let continuation = Mutex<CheckedContinuation<Void, any Error>?>(nil)

        func resume(with result: Result<Void, any Error>) {
            continuation.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }?.resume(with: result)
        }
    }
}
