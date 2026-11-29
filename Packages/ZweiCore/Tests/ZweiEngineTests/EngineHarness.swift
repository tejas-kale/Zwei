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
        routing: ChatEngine.Configuration.Routing = .byTier(privateCloudCompute: .entitled),
        store: (any ChatStore)? = nil,
        workingState: ChatEngine.Configuration.WorkingState = .inMemory,
        callTimeout: CallTimeout = CallTimeout(idle: .seconds(5), total: .seconds(20)),
        labelling: Labelling = .none,
        openRouter: OpenRouter? = nil,
        openRouterKey: String? = "sk-or-test-key",
        lmStudio: LMStudio? = nil,
        auditLog: any AuditLog = InMemoryAuditLog(),
        tools: [ChatTool] = [],
        connections: ChatEngine.ConnectionStatus = ChatEngine.ConnectionStatus()
    ) async throws -> EngineHarness {
        let engine = try await ChatEngine.open(
            ChatEngine.Configuration(
                store: store ?? InMemoryChatStore(),
                workingState: workingState,
                providers: .scripted(providers),
                routing: routing,
                callTimeout: callTimeout,
                labelling: labelling,
                openRouter: openRouter,
                lmStudio: lmStudio,
                auditLog: auditLog,
                tools: tools,
                connections: connections))
        if openRouter != nil, let openRouterKey {
            try await engine.setOpenRouterKey(openRouterKey)
        }
        return EngineHarness(engine: engine, stream: await engine.events())
    }

    var events: [ChatEvent] { recorder.events.withLock { $0 } }

    /// The message's text after each event that touched it, as a view folding the events would show it.
    func textAsShown(of message: MessageID) -> [String] {
        var text = ""
        var shown: [String] = []
        for event in events {
            switch event {
            case .messageAdded(let added) where added.id == message: text = added.text
            case .messageUpdated(let updated) where updated.id == message: text = updated.text
            case .replyDelta(_, message, let delta): text += delta
            default: continue
            }
            shown.append(text)
        }
        return shown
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

    /// Waits for the n-th (1-based) approval request in `chat`.
    func approvalRequest(number n: Int = 1, in chat: ChatID, timeout: Duration = .seconds(10)) async throws
        -> ApprovalRequest
    {
        try await eventually(timeout) {
            let requests = self.events.compactMap { event -> ApprovalRequest? in
                if case .approvalRequested(let request) = event, request.chatID == chat { return request }
                return nil
            }
            return requests.count >= n ? requests[n - 1] : nil
        }
    }

    /// Waits until the engine has emitted `event`.
    func waitFor(_ event: ChatEvent, timeout: Duration = .seconds(5)) async throws {
        _ = try await eventually(timeout) { self.events.contains(event) ? true : nil }
    }
}

extension ScriptedProvider {
    /// A fake of Apple's provider, answering for both its models (on-device and Private Cloud Compute) from one
    /// script. Which model a call went to shows in the reply's author and the audit log.
    static func apple(tokensPerSecond: Double? = 200) -> ScriptedProvider {
        ScriptedProvider(id: "apple", models: ["on-device", "private-cloud-compute"], tokensPerSecond: tokensPerSecond)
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
