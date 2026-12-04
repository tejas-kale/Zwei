import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiSource

/// The scripted runtime with a load that can be held open, as reading a large model's weights takes a while, or made
/// to fail, as it does without enough memory.
private final class SlowLoadingRuntime: LocalModelRuntime {
    struct State {
        var holding = false
        var failure: String?
        var loads = 0
    }

    let scripted = ScriptedLocalModelRuntime()
    let state = Mutex(State())

    func load() async throws {
        while state.withLock({ $0.holding }) { try? await Task.sleep(for: .milliseconds(2)) }
        if let failure = state.withLock({ state -> String? in
            state.loads += 1
            return state.failure
        }) {
            throw LocalModelError(failure)
        }
        try await scripted.load()
    }

    func unload() async { await scripted.unload() }

    func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error> {
        scripted.generate(prompt)
    }
}

/// Serves a one-file model from memory, so a manager can download it into a temporary folder.
private struct InMemoryDownloader: LocalModelDownloader {
    static let data = Data("{}".utf8)

    func files(of repository: LocalModelRepository) async throws -> [LocalModelFile] {
        [LocalModelFile(path: "config.json", size: Int64(Self.data.count))]
    }

    func download(
        _ file: LocalModelFile, of repository: LocalModelRepository, from offset: Int64, appendingTo destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try Self.data.write(to: destination)
    }
}

/// Loading on the Mac (#96): a send while the model warms up waits for it and replies; a model that won't load ends
/// the Turn with an error you can Retry, pointing to Settings.
@Suite struct PrivateModelLoadingTests {
    @MainActor
    private func downloadedManager(_ runtime: SlowLoadingRuntime) async -> LocalModelManager {
        let manager = LocalModelManager(
            repository: LocalModelRepository(modelID: "org/model", revision: "abc", approximateBytes: 2),
            folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            downloader: InMemoryDownloader(), safetyMargin: 0, freeSpace: { _ in 1_000_000 }, loader: runtime)
        await manager.download()
        return manager
    }

    @Test func aSendWhileWarmingUpWaitsForTheLoadThenReplies() async throws {
        let runtime = SlowLoadingRuntime()
        runtime.scripted.script(.text("Ready now."))
        runtime.state.withLock { $0.holding = true }
        let manager = await downloadedManager(runtime)
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.gemini()], localModel: await manager.runtime(runtime))

        await manager.warmUp()
        try await harness.engine.sendPrivately("Hello")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await manager.state == .loading(bytes: 2))
        #expect(runtime.scripted.prompts.isEmpty, "nothing is generated before the model has loaded")

        runtime.state.withLock { $0.holding = false }
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text == "Ready now.")
        #expect(runtime.state.withLock { $0.loads } == 1, "the send joined the warm-up's load")
        #expect(await manager.state == .loaded(bytes: 2))
    }

    @Test func aModelThatWontLoadFailsTheTurnWithRetryAndAPointerToSettings() async throws {
        let gemini = ScriptedProvider.gemini()
        let runtime = SlowLoadingRuntime()
        runtime.state.withLock { $0.failure = "not enough memory" }
        let manager = await downloadedManager(runtime)
        let harness = try await EngineHarness.make(providers: [gemini], localModel: await manager.runtime(runtime))

        try await harness.engine.sendPrivately("Hello")
        let reply = try await harness.settledReply()

        guard case .failed(let failure) = reply.status, case .localModelUnavailable = failure else {
            Issue.record("expected the local model to be unavailable, got \(String(describing: reply.status))")
            return
        }
        #expect(reply.status?.isRetryable == true)
        #expect(runtime.state.withLock { $0.loads } == 1, "a model that won't load isn't tried again within the Turn")
        #expect(failure.pointsToLocalModelSettings)
        #expect(failure.message.contains("not enough memory"))
        #expect(failure.message.contains("Settings"))
        #expect(gemini.requests.isEmpty)
        #expect(runtime.scripted.prompts.isEmpty)
    }

    @Test func aColdLoadLongerThanTheIdleTimeoutStillReplies() async throws {
        let runtime = SlowLoadingRuntime()
        runtime.scripted.script(.text("Loaded at last."))
        runtime.state.withLock { $0.holding = true }
        let manager = await downloadedManager(runtime)
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.gemini()],
            callTimeout: CallTimeout(idle: .milliseconds(300), total: .seconds(20)),
            localModel: await manager.runtime(runtime))

        try await harness.engine.sendPrivately("Hello")
        try await Task.sleep(for: .seconds(1))
        runtime.state.withLock { $0.holding = false }
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete, "loading the model is not a call that has gone quiet")
        #expect(reply.text == "Loaded at last.")
    }

    @Test func stopDuringWarmUpEndsTheTurnAtOnceAndTheLoadCarriesOn() async throws {
        let runtime = SlowLoadingRuntime()
        runtime.state.withLock { $0.holding = true }
        let manager = await downloadedManager(runtime)
        let harness = try await EngineHarness.make(
            providers: [ScriptedProvider.gemini()], localModel: await manager.runtime(runtime))
        await manager.warmUp()
        try await harness.engine.sendPrivately("Hello")
        try await Task.sleep(for: .milliseconds(100))
        // Bounds the test if Stop does wait for the load.
        Task {
            try? await Task.sleep(for: .seconds(3))
            runtime.state.withLock { $0.holding = false }
        }

        let start = ContinuousClock.now
        try await harness.engine.stop()
        #expect(ContinuousClock.now - start < .seconds(1), "Stop doesn't wait for the model to load")
        let reply = try await harness.settledReply()
        #expect(reply.status == .stopped)
        #expect(await manager.state == .loading(bytes: 2), "the model goes on warming up")
    }
}
