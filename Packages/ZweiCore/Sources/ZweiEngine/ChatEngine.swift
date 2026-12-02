import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// Zwei's one entry point for chatting. Views send it intents and render its ``ChatEvent`` stream; nothing else in
/// Zwei talks to PiDurableKit.
///
/// A stub after the delete-first sweep: chats live in memory only, every call goes to one configured model, and the
/// Turn runner that replaces this engine lifts its harness setup, reply lifecycle and ``WorkingStateLock``.
///
/// Intents: ``newChat(title:)``, ``rename(_:to:)``, ``delete(_:)``, ``send(_:in:)``, ``stop(in:)`` and
/// ``retry(in:)``. Reads: ``chats()``, ``messages(in:)`` and ``missingSetup``. Changes arrive on ``events()``.
///
/// Each chat has at most one reply in flight. A reply runs on the kit's durable agent loop, under a per-call
/// watchdog (``CallTimeout``), and settles as complete, stopped or failed.
public actor ChatEngine {
    public struct Configuration: Sendable {
        /// Where the kit keeps its per-device working state (its agent transcripts). Never synced (kit issue 5).
        public enum WorkingState: Sendable {
            case inMemory
            case sqlite(URL)
        }

        /// The model providers the engine registers with the kit.
        public enum Providers: Sendable {
            /// Apple's on-device model and Private Cloud Compute, through the kit's Foundation Models provider.
            case apple
            /// Fakes for tests and previews.
            case scripted([ScriptedProvider])
        }

        public var workingState: WorkingState
        public var providers: Providers
        /// The one model every call goes to, with no fallback.
        public var model: ModelID
        public var callTimeout: CallTimeout
        /// The tools the model may call.
        public var tools: [ChatTool]
        /// Initial connection state of external read-only tools (Gmail, X), reflected in ``ChatEngine/missingSetup``.
        public var connections: ConnectionStatus

        public init(
            workingState: WorkingState, providers: Providers, model: ModelID, callTimeout: CallTimeout = .standard,
            tools: [ChatTool] = [], connections: ConnectionStatus = ConnectionStatus()
        ) {
            self.workingState = workingState
            self.providers = providers
            self.model = model
            self.callTimeout = callTimeout
            self.tools = tools
            self.connections = connections
        }
    }

    /// Whether optional read-only tool accounts (Gmail, X) are connected.
    public struct ConnectionStatus: Sendable, Hashable {
        public var gmailConnected: Bool
        public var xConnected: Bool

        public init(gmailConnected: Bool = false, xConnected: Bool = false) {
            self.gmailConnected = gmailConnected
            self.xConnected = xConnected
        }
    }

    /// The title a chat gets until its first message names it.
    public static let untitled = "New chat"

    /// Licence notices of the agent runtime's bundled code, which the app must show (an acknowledgements screen).
    public static var thirdPartyNotices: String { PiDurable.thirdPartyNotices }

    /// A chat as the engine keeps it, in memory.
    private struct StoredChat: Hashable, Sendable {
        var summary: ChatSummary
        /// Oldest first.
        var messages: [ChatMessage] = []
        /// The kit conversation id of the chat's working state on this device.
        var workingState: String?
    }

    let configuration: Configuration
    let harness: Harness
    private let toolCalls: ToolCalls
    private let lockedPath: String?
    private let connectionStatus: Mutex<ConnectionStatus>
    private var chatsByID: [ChatID: StoredChat] = [:]
    private var replies: [ChatID: Reply] = [:]
    private var subscribers: [UUID: AsyncStream<ChatEvent>.Continuation] = [:]

    private final class Reply: Sendable {
        let messageID: MessageID
        let stopRequested = Mutex(false)
        let conversation = Mutex<Conversation?>(nil)
        init(messageID: MessageID) { self.messageID = messageID }
    }

    // MARK: Opening and closing

    /// Opens the engine: opens the kit's working state and registers the providers.
    public static func open(_ configuration: Configuration) async throws -> ChatEngine {
        let lockedPath = try WorkingStateLock.acquire(configuration.workingState)
        do {
            let models = Models(
                credentials: InMemoryCredentialStore(), builtinProviders: false, catalog: nil, runtime: .shared)
            switch configuration.providers {
            case .apple:
                #if canImport(FoundationModels)
                    try await models.register(FoundationModelsProvider())
                #else
                    throw ChatEngineError.providerUnavailable("Apple Foundation Models")
                #endif
            case .scripted(let providers):
                for provider in providers { try await provider.install(into: models) }
            }
            let storage: PiDurableKit.Storage =
                switch configuration.workingState {
                case .inMemory: .memory
                case .sqlite(let url): .sqlite(at: url)
                }
            let toolCalls = ToolCalls()
            var extensions: [Extension] = []
            if !configuration.tools.isEmpty {
                let kitTools = configuration.tools.map { $0.kitTool(calls: toolCalls) }
                var sections: [PromptSection] = []
                if configuration.tools.contains(where: { $0.name.hasPrefix("gmail_") }) {
                    sections.append(PromptSection("gmail-citations", tag: false, text: GmailTools.citationGuidance))
                }
                if configuration.tools.contains(where: { $0.name.contains("_x_") }) {
                    sections.append(PromptSection("x-citations", tag: false, text: XTools.citationGuidance))
                }
                if configuration.tools.contains(where: { $0.name.hasPrefix("github_") }) {
                    sections.append(PromptSection("github-citations", tag: false, text: GitHubTools.citationGuidance))
                }
                extensions.append(Extension("zwei-tools", tools: kitTools, sections: sections))
            }
            let harness = try await Harness.open(
                storage, models: models, extensions: extensions, settings: Self.kitSettings)
            return ChatEngine(
                configuration: configuration, harness: harness, toolCalls: toolCalls, lockedPath: lockedPath)
        } catch {
            WorkingStateLock.release(lockedPath)
            throw error
        }
    }

    private init(configuration: Configuration, harness: Harness, toolCalls: ToolCalls, lockedPath: String?) {
        self.configuration = configuration
        self.harness = harness
        self.toolCalls = toolCalls
        self.lockedPath = lockedPath
        connectionStatus = Mutex(configuration.connections)
        toolCalls.setOnToolCalled { [weak self] chat, name in await self?.emit(.toolCalled(chat: chat, name: name)) }
    }

    /// Updates the connection status of optional read-only tools (Gmail, X) and emits a setup status change if needed.
    public func updateConnections(_ status: ConnectionStatus) {
        let previous = missingSetup
        connectionStatus.withLock { $0 = status }
        if missingSetup != previous { emit(.setupStatusChanged(missingSetup)) }
    }

    // The engine owns retrying, so the kit must surface a failed call at once. Partial replies commit (and so stream
    // to views) every 50 ms.
    private static let kitSettings = Settings(
        stream: Settings.Stream(maxRetries: 0), retry: Settings.Retry(enabled: false),
        progress: Settings.Progress(partialInterval: .milliseconds(50)))

    /// Stops every reply, closes the kit's working state and ends every event stream.
    public func close() async throws {
        for chat in Array(replies.keys) { try await stop(in: chat) }
        try await harness.close()
        WorkingStateLock.release(lockedPath)
        for continuation in subscribers.values { continuation.finish() }
        subscribers = [:]
    }

    // MARK: Events and reads

    /// A stream of every change from now on. It starts with the current chat list and setup status.
    public func events() -> AsyncStream<ChatEvent> {
        let (stream, continuation) = AsyncStream<ChatEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(.chatListChanged(chats()))
        continuation.yield(.setupStatusChanged(missingSetup))
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    func emit(_ event: ChatEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    /// Every chat, newest first.
    public func chats() -> [ChatSummary] {
        chatsByID.values.map(\.summary).sorted {
            ($0.updatedAt, $0.createdAt, $0.id.rawValue) > ($1.updatedAt, $1.createdAt, $1.id.rawValue)
        }
    }

    /// A chat's messages, oldest first.
    public func messages(in chat: ChatID) throws -> [ChatMessage] {
        try stored(chat).messages
    }

    /// What is not connected. Empty when everything is.
    public nonisolated var missingSetup: [SetupGap] {
        let connections = connectionStatus.withLock { $0 }
        var gaps: [SetupGap] = []
        if !connections.gmailConnected { gaps.append(.gmailNotConnected) }
        if !connections.xConnected { gaps.append(.xNotConnected) }
        return gaps
    }

    // MARK: Chat intents

    /// Starts an empty chat. Its title comes from its first message unless one is given.
    @discardableResult
    public func newChat(title: String? = nil) async throws -> ChatSummary {
        let summary = ChatSummary(title: title ?? Self.untitled, createdAt: Date())
        chatsByID[summary.id] = StoredChat(summary: summary)
        emit(.chatListChanged(chats()))
        return summary
    }

    public func rename(_ chat: ChatID, to title: String) async throws {
        var stored = try stored(chat)
        stored.summary.title = title
        stored.summary.updatedAt = Date()
        chatsByID[chat] = stored
        emit(.chatListChanged(chats()))
    }

    /// Deletes a chat and its messages, stopping its reply first.
    public func delete(_ chat: ChatID) async throws {
        _ = try stored(chat)
        if replies[chat] != nil { try await stop(in: chat) }
        chatsByID[chat] = nil
        emit(.chatDeleted(chat))
        emit(.chatListChanged(chats()))
    }

    // MARK: Message intents

    /// Sends the user's message and starts the reply. Returns once both messages exist; the reply streams on
    /// ``events()``.
    ///
    /// - Throws: ``ChatEngineError/replyInProgress(_:)`` while the chat's previous reply is still being written.
    @discardableResult
    public func send(_ text: String, in chat: ChatID) async throws -> ChatMessage {
        var stored = try stored(chat)
        guard replies[chat] == nil else { throw ChatEngineError.replyInProgress(chat) }
        let now = Date()
        let message = ChatMessage(chatID: chat, role: .user, text: text, status: .complete, createdAt: now)
        stored.messages.append(message)
        stored.summary.updatedAt = now
        if stored.summary.title == Self.untitled, stored.messages.count == 1 {
            stored.summary.title = Self.title(from: text)
        }
        chatsByID[chat] = stored
        emit(.messageAdded(message))
        emit(.chatListChanged(chats()))
        try await startReply(in: chat, prompt: message, replacing: nil)
        return message
    }

    /// Stops the chat's reply. The text written so far stays, and the reply settles as ``MessageStatus/stopped``.
    /// Does nothing when no reply is in flight.
    public func stop(in chat: ChatID) async throws {
        guard let reply = replies[chat] else { return }
        reply.stopRequested.withLock { $0 = true }
        if let conversation = reply.conversation.withLock({ $0 }) {
            // The kit's abort returns once the provider call ends, which a hung provider may never do; the watchdog
            // bounds the wait below instead.
            Task { try? await conversation.abort() }
        }
        // Wait for the reply to settle, so a send straight after a stop is accepted.
        while replies[chat] === reply { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Answers the chat's last user message again, replacing its stopped or failed reply.
    ///
    /// - Throws: ``ChatEngineError/nothingToRetry(_:)`` unless the chat ends with a stopped or failed reply.
    public func retry(in chat: ChatID) async throws {
        let stored = try stored(chat)
        guard replies[chat] == nil else { throw ChatEngineError.replyInProgress(chat) }
        guard let last = stored.messages.last, last.role == .assistant, last.status.isRetryable,
            let prompt = stored.messages.last(where: { $0.role == .user })
        else { throw ChatEngineError.nothingToRetry(chat) }
        try await startReply(in: chat, prompt: prompt, replacing: last)
    }

    // MARK: Replies

    private func startReply(in chat: ChatID, prompt: ChatMessage, replacing previous: ChatMessage?) async throws {
        var stored = try stored(chat)
        let model = configuration.model
        var message: ChatMessage
        if var previous {
            previous.text = ""
            previous.status = .streaming
            previous.author = model
            message = previous
            stored.messages[stored.messages.count - 1] = message
        } else {
            message = ChatMessage(
                chatID: chat, role: .assistant, text: "", author: model, status: .streaming, createdAt: Date())
            stored.messages.append(message)
        }
        let reply = Reply(messageID: message.id)
        replies[chat] = reply
        chatsByID[chat] = stored
        if previous == nil { emit(.messageAdded(message)) } else { emit(.messageUpdated(message)) }

        // The call is submitted before this returns; the reply then streams, and settles, in the background.
        let call = await call(model, with: prompt, in: chat, freshConversation: previous != nil, for: reply)
        Task { await self.finish(chat, reply: reply, call: call) }
    }

    /// One model call for a reply: submitted, or failed before anything was sent.
    private enum Call {
        case submitted(Submission, AgentEventStream)
        case settled(Outcome)
    }

    /// Submits the reply's prompt to `model`, in the chat's working conversation or, with `freshConversation`, in a
    /// fork without the last prompt (so it is never in the transcript twice).
    private func call(
        _ model: ModelID, with prompt: ChatMessage, in chat: ChatID, freshConversation: Bool, for reply: Reply
    ) async -> Call {
        do {
            let conversation = try await workingConversation(for: chat, model: model, retrying: freshConversation)
            reply.conversation.withLock { $0 = conversation }
            toolCalls.expect(conversation.id, chat: chat, requestID: reply.messageID)
            let events = try await harness.watchEvents(conversation.id)
            return .submitted(try await conversation.submit(prompt.text, whenBusy: .reject), events)
        } catch {
            return .settled(.failed(String(describing: error)))
        }
    }

    /// Streams the reply's call until it settles, then settles the reply.
    private func finish(_ chat: ChatID, reply: Reply, call: Call) async {
        let outcome: Outcome
        switch call {
        case .settled(let settled):
            outcome = settled
        case .submitted(let submission, let events):
            let messageID = reply.messageID
            outcome = await Self.drive(
                submission, events: events, harness: harness, timeout: configuration.callTimeout
            ) { text in await self.showProgress(text, of: messageID, in: chat) }
        }
        await settle(chat, reply: reply, outcome: outcome)
    }

    /// Shows the reply's text so far: a delta when it only grew, else the whole message.
    private func showProgress(_ text: String, of message: MessageID, in chat: ChatID) {
        guard var stored = chatsByID[chat], let index = stored.messages.lastIndex(where: { $0.id == message }),
            stored.messages[index].status == .streaming, stored.messages[index].text != text
        else { return }
        let previous = stored.messages[index].text
        stored.messages[index].text = text
        chatsByID[chat] = stored
        if text.hasPrefix(previous) {
            emit(.replyDelta(chat, message, String(text.dropFirst(previous.count))))
        } else {
            emit(.messageUpdated(stored.messages[index]))
        }
    }

    private func settle(_ chat: ChatID, reply: Reply, outcome: Outcome) async {
        let stopped = reply.stopRequested.withLock { $0 }
        if case .timedOut = outcome, let conversation = reply.conversation.withLock({ $0 }) {
            // Settle now; the abandoned call is aborted in the background, and the chat's next reply forks a fresh
            // working conversation if this one is still busy.
            Task { try? await conversation.abort() }
        }
        defer { if replies[chat] === reply { replies[chat] = nil } }
        guard var stored = chatsByID[chat],
            let index = stored.messages.lastIndex(where: { $0.id == reply.messageID })
        else { return }
        var message = stored.messages[index]
        switch outcome {
        case .answered(let text, let author):
            message.text = text
            message.author = author ?? message.author
            message.status = .complete
            if let conversation = reply.conversation.withLock({ $0 }) {
                let captured = toolCalls.takeResults(conversation.id)
                message.toolResults = captured.results
                message.citations = captured.citations
            }
        case _ where stopped:
            message.status = .stopped
        case .timedOut:
            message.status = .failed(.timedOut)
        case .failed(let detail):
            message.status = .failed(.providerError(detail))
        }
        stored.messages[index] = message
        stored.summary.updatedAt = max(stored.summary.updatedAt, Date())
        chatsByID[chat] = stored
        emit(.messageUpdated(message))
        emit(.chatListChanged(chats()))
    }

    // MARK: Driving one provider call

    enum Outcome: Sendable {
        case answered(text: String, author: ModelID?)
        case failed(String)
        case timedOut
    }

    /// Streams one submission's reply until it settles, or until the watchdog gives up on it.
    static func drive(
        _ submission: Submission, events: AgentEventStream, harness: Harness, timeout: CallTimeout,
        onProgress: @escaping @Sendable (_ textSoFar: String) async -> Void
    ) async -> Outcome {
        let lastProgress = Mutex(ContinuousClock.now)
        let started = ContinuousClock.now
        return await withTaskGroup(of: Outcome?.self) { group in
            // Progress and the settled submission, in commit order, so all progress lands before the reply settles.
            group.addTask {
                var draft = DraftText()
                do {
                    for try await batch in events {
                        for event in batch {
                            switch event {
                            case .messageStart(.assistant(let message)):
                                lastProgress.withLock { $0 = .now }
                                draft = DraftText(message)
                                await onProgress(draft.text)
                            case .messageUpdate(let changes, _):
                                lastProgress.withLock { $0 = .now }
                                for change in changes { draft.apply(change) }
                                await onProgress(draft.text)
                            case .messageStart, .turnStart, .runStart:
                                lastProgress.withLock { $0 = .now }
                            case .submission(let record) where record.id == submission.id && record.isSettled:
                                return await outcome(of: record, harness: harness)
                            default: break
                            }
                        }
                    }
                } catch {}
                return nil
            }
            // Fallback in case the event stream ends or misses the settled record.
            group.addTask {
                guard let record = try? await submission.wait() else { return nil }
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return nil }
                return await outcome(of: record, harness: harness)
            }
            // The watchdog (kit issue 4).
            group.addTask {
                let tick = min(timeout.idle / 4, .milliseconds(250))
                while !Task.isCancelled {
                    try? await Task.sleep(for: tick)
                    let now = ContinuousClock.now
                    if now - lastProgress.withLock({ $0 }) > timeout.idle || now - started > timeout.total {
                        return .timedOut
                    }
                }
                return nil
            }
            var result: Outcome = .failed("The reply ended without an answer")
            for await outcome in group {
                if let outcome {
                    result = outcome
                    break
                }
            }
            group.cancelAll()
            return result
        }
    }

    /// The in-flight assistant message's text, rebuilt from the kit's message changes.
    struct DraftText {
        private var blocks: [Int: String] = [:]

        init() {}

        init(_ message: AssistantMessage) {
            for (index, block) in message.content.enumerated() { blocks[index] = block.text }
        }

        var text: String { blocks.keys.sorted().compactMap { blocks[$0] }.joined() }

        mutating func apply(_ change: MessageChange) {
            switch change {
            case .blockStart(let index, let block), .block(let index, let block): blocks[index] = block.text
            case .textDelta(let index, let delta): blocks[index, default: ""] += delta
            case .message(let message): self = DraftText(message)
            case .thinkingDelta, .toolCallDelta, .other: break
            }
        }
    }

    private static func outcome(of record: SubmissionRecord, harness: Harness) async -> Outcome {
        switch record.status {
        case .done(_, let answer?):
            guard let message = try? await harness.commit({ tx in try await tx.entry(answer)?.assistantMessage }) else {
                return .failed("The answer could not be read")
            }
            if message.stopReason == .error {
                return .failed(message.errorMessage ?? "The model call failed")
            }
            return .answered(
                text: message.text, author: ModelID(provider: message.provider.rawValue, model: message.model))
        case .done(_, nil):
            return .failed("The model gave no answer")
        case .unanswered(_, let reason, let detail):
            return .failed(detail?.stringValue ?? reason)
        case .queued, .placed:
            return .failed("The reply did not settle")
        }
    }

    // MARK: Working state

    /// The kit conversation the chat's next reply runs in.
    ///
    /// Normally the chat's existing conversation. When retrying, or when the existing one is still busy with a call
    /// the watchdog abandoned, a fork holding the history up to, but not including, the last user message, so that
    /// prompt is never sent twice and a hung call cannot block the chat.
    private func workingConversation(for chat: ChatID, model: ModelID, retrying: Bool) async throws -> Conversation {
        let stored = try stored(chat)
        let agent = AgentChange(model: ModelRef(provider: ProviderID(model.provider), modelId: model.model))
        let conversation: Conversation
        if let existing = try await Self.conversation(stored.workingState, in: harness) {
            let view = try await existing.view()
            if !retrying, !view.isBusy {
                try await existing.configure(agent)
                return existing
            }
            let entries = view.entries
            switch entries.lastIndex(where: { $0.kind == .user }) {
            case nil:
                if !view.isBusy {
                    try await existing.configure(agent)
                    return existing
                }
                conversation = try await harness.createConversation(agent: agent)
            case let lastUser? where lastUser == entries.startIndex:
                conversation = try await harness.createConversation(agent: agent)
            case let lastUser?:
                conversation = try await existing.fork(at: entries[lastUser - 1].id, agent: agent)
            }
        } else {
            // No working state on this device yet (a chat synced from another device, or one whose history another
            // device changed): start one from the chat's history before the prompt.
            let history = Self.history(before: stored.messages)
            conversation = try await harness.createConversation(agent: agent) { tx, id in
                for message in history { try await tx.append(message, to: id) }
            }
        }
        chatsByID[chat]?.workingState = String(conversation.id.rawValue)
        return conversation
    }

    /// A chat's answered turns before its last user message (the prompt about to be sent): what a model is sent
    /// before the prompt. Replies that never answered are left out.
    private static func answeredTurns(before messages: [ChatMessage]) -> [ChatMessage] {
        guard let prompt = messages.lastIndex(where: { $0.role == .user }) else { return [] }
        return messages[..<prompt].filter { message in
            switch message.role {
            case .user: true
            case .assistant: message.status == .complete || (message.status == .stopped && !message.text.isEmpty)
            }
        }
    }

    /// The kit entries that replay ``answeredTurns(before:)``.
    private static func history(before messages: [ChatMessage]) -> [EntryDraft] {
        var entries: [EntryDraft] = []
        for message in answeredTurns(before: messages) {
            switch message.role {
            case .user:
                let user = UserMessage(content: [.text(message.text)], timestamp: message.createdAt)
                entries.append(EntryDraft(kind: .user, model: [.user(user)]))
            case .assistant:
                for result in message.toolResults {
                    let note = UserMessage(
                        content: [.text("[Tool \(result.toolName)]\n\(result.text)")], timestamp: message.createdAt)
                    entries.append(
                        EntryDraft(
                            kind: .user,
                            data: .object([
                                "zweiToolName": .string(result.toolName),
                                "zweiToolText": .string(result.text),
                            ]),
                            model: [.user(note)]))
                }
                let assistant = AssistantMessage(
                    content: [.text(message.text)], provider: ProviderID(message.author?.provider ?? ""),
                    model: message.author?.model ?? "", timestamp: message.createdAt)
                entries.append(EntryDraft(kind: .assistant, model: [.assistant(assistant)]))
            }
        }
        return entries
    }

    private static func conversation(_ workingState: String?, in harness: Harness) async throws -> Conversation? {
        guard let workingState, let raw = Int(workingState) else { return nil }
        return try await harness.conversation(ConversationID(raw))
    }

    // MARK: Helpers

    private func stored(_ chat: ChatID) throws -> StoredChat {
        guard let stored = chatsByID[chat] else { throw ChatEngineError.chatNotFound(chat) }
        return stored
    }

    static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return untitled }
        return trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : trimmed
    }
}

/// Exactly one engine per working-state file in this process (kit issue 5: two harnesses on one store both resume
/// unfinished runs, so tool calls run twice).
enum WorkingStateLock {
    private static let open = Mutex<Set<String>>([])

    static func acquire(_ state: ChatEngine.Configuration.WorkingState) throws -> String? {
        guard case .sqlite(let url) = state else { return nil }
        let path = url.standardizedFileURL.path
        try open.withLock { paths in
            guard paths.insert(path).inserted else { throw ChatEngineError.workingStateInUse(url) }
        }
        return path
    }

    static func release(_ path: String?) {
        guard let path else { return }
        _ = open.withLock { $0.remove(path) }
    }
}
