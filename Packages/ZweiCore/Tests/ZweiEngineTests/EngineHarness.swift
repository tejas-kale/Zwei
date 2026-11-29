import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

struct TestTimeout: Error {}

/// Opens a ChatEngine on scripted providers and records every event it emits, as a view would see them.
final class EngineHarness: Sendable {
    let engine: ChatEngine
    private let recorder = Recorder()
    private let collector: Task<Void, Never>

    private final class Recorder: Sendable {
        let events = Mutex<[ChatEvent]>([])
    }

    private init(engine: ChatEngine, stream: AsyncStream<ChatEvent>) {
        self.engine = engine
        let recorder = recorder
        collector = Task {
            for await event in stream { recorder.events.withLock { $0.append(event) } }
        }
    }

    deinit { collector.cancel() }

    static func make(
        providers: [ScriptedProvider],
        model: ModelID,
        store: (any ChatStore)? = nil,
        callTimeout: CallTimeout = CallTimeout(idle: .seconds(5), total: .seconds(20))
    ) async throws -> EngineHarness {
        let engine = try await ChatEngine.open(
            ChatEngine.Configuration(
                store: store ?? InMemoryChatStore(),
                workingState: .inMemory,
                providers: .scripted(providers),
                model: model,
                callTimeout: callTimeout))
        return EngineHarness(engine: engine, stream: await engine.events())
    }

    var events: [ChatEvent] { recorder.events.withLock { $0 } }

    /// The text the engine streamed for one reply, joined from its deltas.
    func streamedText(of message: MessageID) -> String {
        events.compactMap { event in
            if case .replyDelta(_, message, let delta) = event { return delta }
            return nil
        }.joined()
    }

    /// Waits for the latest assistant message in `chat` to leave `.streaming`, as announced by the event stream.
    func settledReply(in chat: ChatID, timeout: Duration = .seconds(15)) async throws -> ChatMessage {
        try await eventually(timeout) {
            self.events.reversed().lazy.compactMap { event -> ChatMessage? in
                if case .messageUpdated(let message) = event, message.chatID == chat, message.role == .assistant,
                    message.status != .streaming
                {
                    return message
                }
                return nil
            }.first
        }
    }

    /// Waits for the n-th (1-based) settled assistant message in `chat`.
    func settledReply(number n: Int, in chat: ChatID, timeout: Duration = .seconds(15)) async throws -> ChatMessage {
        try await eventually(timeout) {
            let settled = self.events.compactMap { event -> ChatMessage? in
                if case .messageUpdated(let message) = event, message.chatID == chat, message.role == .assistant,
                    message.status != .streaming
                {
                    return message
                }
                return nil
            }
            return settled.count >= n ? settled[n - 1] : nil
        }
    }

    /// Waits until a reply in `chat` has streamed some text.
    func waitForStreaming(in chat: ChatID, timeout: Duration = .seconds(10)) async throws {
        _ = try await eventually(timeout) {
            self.events.contains { if case .replyDelta(chat, _, _) = $0 { true } else { false } } ? true : nil
        }
    }

    /// The most recent chat list the engine announced.
    var lastChatList: [ChatSummary]? {
        events.reversed().lazy.compactMap { if case .chatListChanged(let list) = $0 { list } else { nil } }.first
    }
}

func eventually<T: Sendable>(_ timeout: Duration, _ probe: @escaping @Sendable () async throws -> T?) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = try await probe() { return value }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TestTimeout()
}
