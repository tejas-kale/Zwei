import Foundation
import Synchronization
import Testing
import ZweiLocalModel

/// A clock that moves only when a test advances it.
final class TestClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: Sleeper] = [:]
    }

    private let state = Mutex(State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }
    /// How many sleeps are waiting.
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumeNow = state.withLock { state -> Bool in
                    if Task.isCancelled || deadline <= state.now { return true }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return false
                }
                if resumeNow {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { continuation.resume() }
                }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time on, waking every sleep that is due.
    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers.removeValue(forKey: id) }
            return Array(due.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// A fake model loader: counts loads and unloads, can fail, and can hold a load open until released.
final class FakeLoader: LocalModelLoader {
    struct State {
        var loads = 0
        var unloads = 0
        var loaded = false
        var failure: String?
        var holding = false
    }

    let state = Mutex(State())

    var loads: Int { state.withLock { $0.loads } }
    var unloads: Int { state.withLock { $0.unloads } }
    var isLoaded: Bool { state.withLock { $0.loaded } }

    func load() async throws {
        // Like reading weights from disk, a held load runs to the end even when its task is cancelled.
        while state.withLock({ $0.holding }) { try? await Task.sleep(for: .milliseconds(2)) }
        try state.withLock { state in
            state.loads += 1
            if let failure = state.failure { throw LocalModelError(failure) }
            state.loaded = true
        }
    }

    func unload() async {
        state.withLock { state in
            state.unloads += 1
            state.loaded = false
        }
    }
}

/// Waits until `condition` holds, failing after a second.
@MainActor
func eventually(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<500 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("condition never held", sourceLocation: sourceLocation)
}

/// The model in memory only while it's in use (#96): loading on warm-up, unloading on request and after 15 idle
/// minutes, reloading for a send, and failing to load with a reason.
@MainActor
@Suite struct LocalModelLoadingTests {
    let repository = LocalModelRepository(modelID: "org/model", revision: "abc123", approximateBytes: 30)
    let files = ["config.json": "{}", "model.safetensors": "weights weights"]
    var totalBytes: Int64 { Int64(files.values.map(\.utf8.count).reduce(0, +)) }

    private func downloadedManager(loader: FakeLoader, clock: TestClock = TestClock()) async -> LocalModelManager {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manager = LocalModelManager(
            repository: repository, folder: folder, downloader: FakeDownloader(files), safetyMargin: 0,
            freeSpace: { _ in 1_000_000_000 }, loader: loader, clock: clock)
        await manager.download()
        return manager
    }

    @Test func warmingUpLoadsTheModel() async throws {
        let loader = FakeLoader()
        loader.state.withLock { $0.holding = true }
        let manager = await downloadedManager(loader: loader)

        manager.warmUp()
        #expect(manager.state == .loading(bytes: totalBytes))
        #expect(manager.isModelAvailable)

        loader.state.withLock { $0.holding = false }
        await eventually { manager.state == .loaded(bytes: totalBytes) }
        #expect(loader.loads == 1)
        #expect(loader.isLoaded)
    }

    @Test func switchingOffUnloadsAtOnce() async throws {
        let loader = FakeLoader()
        let manager = await downloadedManager(loader: loader)
        try await manager.load()

        await manager.unload()

        #expect(manager.state == .downloaded(bytes: totalBytes))
        #expect(loader.unloads == 1)
        #expect(!loader.isLoaded)
        #expect(manager.isModelAvailable, "the weights are still on the device")
    }

    @Test func switchingOffWhileWarmingUpLeavesNothingLoaded() async throws {
        let loader = FakeLoader()
        loader.state.withLock { $0.holding = true }
        let manager = await downloadedManager(loader: loader)
        manager.warmUp()

        await manager.unload()
        loader.state.withLock { $0.holding = false }

        await eventually { loader.loads == 1 && !loader.isLoaded }
        #expect(manager.state == .downloaded(bytes: totalBytes))
    }

    @Test func unloadsAfterFifteenMinutesWithoutAPrivateCall() async throws {
        let loader = FakeLoader()
        let clock = TestClock()
        let manager = await downloadedManager(loader: loader, clock: clock)
        try await manager.prepareForCall()
        manager.callFinished()
        await eventually { clock.sleeperCount == 1 }

        clock.advance(by: .seconds(14 * 60))
        try await Task.sleep(for: .milliseconds(20))
        #expect(manager.state == .loaded(bytes: totalBytes), "still loaded after 14 minutes")

        clock.advance(by: .seconds(60))
        await eventually { manager.state == .downloaded(bytes: totalBytes) }
        #expect(loader.unloads == 1)
    }

    @Test func aCallRestartsTheIdleCountdownAndNeverUnloadsMidCall() async throws {
        let loader = FakeLoader()
        let clock = TestClock()
        let manager = await downloadedManager(loader: loader, clock: clock)
        try await manager.load()
        await eventually { clock.sleeperCount == 1 }

        clock.advance(by: .seconds(10 * 60))
        try await manager.prepareForCall()
        #expect(clock.sleeperCount == 0, "no countdown while a call runs")
        clock.advance(by: .seconds(30 * 60))
        try await Task.sleep(for: .milliseconds(20))
        #expect(manager.state == .loaded(bytes: totalBytes))

        manager.callFinished()
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(10 * 60))
        try await Task.sleep(for: .milliseconds(20))
        #expect(manager.state == .loaded(bytes: totalBytes), "the countdown started again when the call ended")
        clock.advance(by: .seconds(5 * 60))
        await eventually { manager.state == .downloaded(bytes: totalBytes) }
    }

    @Test func theNextCallReloadsAnUnloadedModelSilently() async throws {
        let loader = FakeLoader()
        let manager = await downloadedManager(loader: loader)
        try await manager.load()
        await manager.unload()

        try await manager.prepareForCall()

        #expect(manager.state == .loaded(bytes: totalBytes))
        #expect(loader.loads == 2)
        #expect(loader.isLoaded)
    }

    @Test func aCallDuringWarmUpWaitsForTheLoad() async throws {
        let loader = FakeLoader()
        loader.state.withLock { $0.holding = true }
        let manager = await downloadedManager(loader: loader)
        manager.warmUp()

        let call = Task { try await manager.prepareForCall() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(manager.state == .loading(bytes: totalBytes))
        loader.state.withLock { $0.holding = false }
        try await call.value

        #expect(manager.state == .loaded(bytes: totalBytes))
        #expect(loader.loads == 1, "the call joined the warm-up's load")
    }

    @Test func aFailedLoadReportsWhyAndTheNextCallTriesAgain() async throws {
        let loader = FakeLoader()
        loader.state.withLock { $0.failure = "not enough memory" }
        let manager = await downloadedManager(loader: loader)

        await #expect(throws: LocalModelError.self) { try await manager.prepareForCall() }
        guard case .failed(.loadFailed(let reason)) = manager.state else {
            Issue.record("expected a failed load, got \(manager.state)")
            return
        }
        #expect(reason.contains("not enough memory"))
        #expect(manager.isModelAvailable, "Private can still be switched on to try again")

        loader.state.withLock { $0.failure = nil }
        try await manager.prepareForCall()
        #expect(manager.state == .loaded(bytes: totalBytes))
    }

    @Test func aLoadWithTheFilesGoneFailsAndPointsToSettings() async throws {
        let loader = FakeLoader()
        let manager = await downloadedManager(loader: loader)
        try FileManager.default.removeItem(at: manager.folder.appendingPathComponent("model.safetensors"))

        do {
            try await manager.prepareForCall()
            Issue.record("expected the load to fail")
        } catch {
            #expect(String(describing: error).contains("Settings"))
        }
        guard case .failed(.loadFailed) = manager.state else {
            Issue.record("expected a failed load, got \(manager.state)")
            return
        }
        #expect(loader.loads == 0)

        await manager.download()
        #expect(manager.state == .downloaded(bytes: totalBytes), "Retry in Settings downloads the files again")
    }
}
