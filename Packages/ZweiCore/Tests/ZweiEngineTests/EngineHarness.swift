import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiSource

struct TestTimeout: Error {}

/// Opens a TurnRunner on scripted providers and records every event it emits, as a view would see them.
final class EngineHarness: Sendable {
    let engine: TurnRunner
    var source: SourceStore { engine.source }
    private let recorder = Recorder()
    private let collector: Task<Void, Never>

    private final class Recorder: Sendable {
        let events = Mutex<[TurnEvent]>([])
    }

    private init(engine: TurnRunner, stream: AsyncStream<TurnEvent>) {
        self.engine = engine
        let recorder = recorder
        collector = Task {
            for await event in stream { recorder.events.withLock { $0.append(event) } }
        }
    }

    deinit { collector.cancel() }

    static let device = DeviceID("test-iphone")

    static func make(
        providers: [ScriptedProvider],
        source: SourceStore? = nil,
        router: (any BrainRouter)? = nil,
        callTimeout: CallTimeout = CallTimeout(idle: .seconds(5), total: .seconds(20)),
        retryDelay: Duration = .zero,
        tools: [ChatTool] = [],
        connections: TurnRunner.ConnectionStatus = TurnRunner.ConnectionStatus(),
        activity: ActivityStore? = nil,
        localModel: (any LocalModelRuntime)? = nil
    ) async throws -> EngineHarness {
        try await make(
            providers: .scripted(providers), source: source, router: router, callTimeout: callTimeout,
            retryDelay: retryDelay, tools: tools, connections: connections, activity: activity,
            localModel: localModel)
    }

    static func make(
        providers: TurnRunner.Configuration.Providers,
        source: SourceStore? = nil,
        router: (any BrainRouter)? = nil,
        callTimeout: CallTimeout = CallTimeout(idle: .seconds(5), total: .seconds(20)),
        retryDelay: Duration = .zero,
        tools: [ChatTool] = [],
        connections: TurnRunner.ConnectionStatus = TurnRunner.ConnectionStatus(),
        activity: ActivityStore? = nil,
        localModel: (any LocalModelRuntime)? = nil
    ) async throws -> EngineHarness {
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: try source ?? SourceStore.open(at: nil, device: device),
                providers: providers,
                router: router,
                callTimeout: callTimeout,
                retryDelay: retryDelay,
                tools: tools,
                connections: connections,
                activity: activity,
                localModel: localModel))
        return EngineHarness(engine: engine, stream: await engine.events())
    }

    var events: [TurnEvent] { recorder.events.withLock { $0 } }

    /// The reply's text after each event that touched it, as a view folding the events would show it.
    func textAsShown(of message: EntryID) -> [String] {
        var text = ""
        var shown: [String] = []
        for event in events {
            switch event {
            case .replyStarted(let reply) where reply.message == message: text = reply.text
            case .replyDelta(message, let delta): text += delta
            case .replyRewritten(message, let whole): text = whole
            case .entryAdded(let entry) where entry.kind == .reply && entry.target == message: text = entry.text
            default: continue
            }
            shown.append(text)
        }
        return shown
    }

    /// Waits for the n-th (1-based) reply this device added to Source.
    func settledReply(number n: Int = 1, timeout: Duration = .seconds(15)) async throws -> SourceEntry {
        try await eventually(timeout) {
            let replies = self.events.compactMap { event -> SourceEntry? in
                if case .entryAdded(let entry) = event, entry.kind == .reply, entry.device == Self.device { return entry }
                return nil
            }
            return replies.count >= n ? replies[n - 1] : nil
        }
    }

    /// Waits until a reply has streamed some text.
    func waitForStreaming(timeout: Duration = .seconds(10)) async throws {
        _ = try await eventually(timeout) {
            self.events.contains { if case .replyDelta = $0 { true } else { false } } ? true : nil
        }
    }

    /// The Chat as views show it: the newest entries of Source, folded.
    func chat() throws -> [SourceEntry] { ChatTimeline(try source.newest(100)).entries }
}

extension ScriptedProvider {
    /// A fake of Gemini, answering for every Brain from one script. Which Brain a call went to shows in the reply's
    /// author.
    static func gemini(tokensPerSecond: Double? = 200) -> ScriptedProvider {
        ScriptedProvider(id: Brain.provider, models: Brain.geminiBrains.map(\.modelID), tokensPerSecond: tokensPerSecond)
    }
}

extension ScriptedRequest {
    /// The texts of the user and assistant turns, without the "[Now: …]" line the engine puts before each Turn's
    /// message.
    var texts: [String] { transcript.map { withoutNow($0.text) } }
}

extension ScriptedProvider {
    /// The latest user prompt of every call, without the "[Now: …]" line.
    var receivedMessages: [String] { receivedPrompts.map(withoutNow) }
}

/// `text` without a leading "[Now: …]" line and the blank line after it.
func withoutNow(_ text: String) -> String {
    text.replacingOccurrences(of: #"^\[Now: [^\]\n]*\]\n\n"#, with: "", options: .regularExpression)
}

func eventually<T: Sendable>(_ timeout: Duration, _ probe: @escaping @Sendable () async throws -> T?) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = try await probe() { return value }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TestTimeout()
}
