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
/// Intents: ``newChat(title:)``, ``rename(_:to:)``, ``delete(_:)``, ``send(_:label:in:)``, ``stop(in:)`` and
/// ``retry(in:)``, ``askStronger(in:)``, plus ``refresh()`` to pick up other devices' changes. Reads: ``chats()``,
/// ``messages(in:)`` and ``missingSetup``. Changes arrive on ``events()``.
///
/// Each chat has at most one reply in flight. A reply runs on the kit's durable agent loop, under a per-call
/// watchdog (``CallTimeout``), and settles as complete, stopped or failed. ``Router`` picks the model for each of
/// its calls.
///
/// Extension points for later tickets: ``Router`` (new routes and availability), the providers
/// (`Configuration.Providers`), and new ``ChatEvent`` cases.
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

        public var store: any ChatStore
        public var workingState: WorkingState
        public var providers: Providers
        /// How the engine picks the model for each call.
        public var routing: Routing
        public var callTimeout: CallTimeout
        /// The privacy classifier, its limits and the training-example store.
        public var labelling: Labelling
        /// OpenRouter, registered alongside ``providers`` when set. Its every request requires zero data retention.
        public var openRouter: OpenRouter?
        /// LM Studio on the owner's Mac, used for P2 chats after on-device when reachable.
        public var lmStudio: LMStudio?
        /// In-process local LLM runner (e.g. MLX Gemma 4 E2B/E4B).
        public var localRunner: (any LocalModelRunner)?
        /// The currently downloaded and ready on-device Gemma 4 model, if any.
        public var localGemmaModel: ModelID?
        /// User-configured order of model tiers to try for Private (P2) chats.
        public var p2ModelOrder: [P2RouteStep]
        /// Where API keys live.
        public var credentials: Credentials
        /// Where every model call the engine makes is recorded.
        public var auditLog: any AuditLog
        /// The tools the model may call. Each declares the tier of what it returns, which taints the chat.
        public var tools: [ChatTool]
        /// Initial connection state of external read-only tools (Gmail, X), reflected in ``ChatEngine/missingSetup``.
        public var connections: ConnectionStatus

        /// Where the engine keeps provider API keys (the OpenRouter key).
        public enum Credentials: Sendable {
            /// Forgotten when the engine closes. For tests and previews.
            case inMemory
            /// The Keychain, synced through iCloud Keychain, under this service.
            case keychain(service: String)
        }

        /// How the engine picks the model for each call.
        public enum Routing: Sendable, Hashable {
            /// ``Router`` decides from each message's tier, the failures so far and what is available.
            case byTier(privateCloudCompute: PrivateCloudComputeAccess)
            /// Every call goes to this one model, with no fallback. For previews, and for tests that must reach a model
            /// the router never picks (such as the zero-retention gate's).
            case pinned(ModelID)
        }

        /// Whether the app may call Private Cloud Compute, which needs Apple's managed entitlement.
        public enum PrivateCloudComputeAccess: Sendable, Hashable {
            case entitled
            /// P0 and P1 go to OpenRouter instead, and ``ChatEngine/missingSetup`` says so.
            case missingEntitlement
        }

        public init(
            store: any ChatStore, workingState: WorkingState, providers: Providers, routing: Routing,
            callTimeout: CallTimeout = .standard, labelling: Labelling = .none, openRouter: OpenRouter? = nil,
            lmStudio: LMStudio? = nil, localRunner: (any LocalModelRunner)? = nil, localGemmaModel: ModelID? = nil,
            p2ModelOrder: [P2RouteStep] = P2RouteStep.defaultOrder,
            credentials: Credentials = .inMemory,
            auditLog: any AuditLog = InMemoryAuditLog(), tools: [ChatTool] = [],
            connections: ConnectionStatus = ConnectionStatus()
        ) {
            self.store = store
            self.workingState = workingState
            self.providers = providers
            self.routing = routing
            self.callTimeout = callTimeout
            self.labelling = labelling
            self.openRouter = openRouter
            self.lmStudio = lmStudio
            self.localRunner = localRunner
            self.localGemmaModel = localGemmaModel
            self.p2ModelOrder = p2ModelOrder
            self.credentials = credentials
            self.auditLog = auditLog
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

    let configuration: Configuration
    let harness: Harness
    private let models: Models
    private let credentials: any CredentialStore
    private let gate: ZeroRetentionGate
    let recorder: AuditRecorder
    private let callGuard: CallGuard
    private let lockedPath: String?
    private var openRouter: OpenRouter?
    private var lmStudio: LMStudio?
    private var localGemmaModel: ModelID?
    private var p2ModelOrder: [P2RouteStep]
    private let hasLMStudio: Mutex<Bool>
    private let hasOpenRouterKey: Mutex<Bool>
    private let connectionStatus: Mutex<ConnectionStatus>
    private var macReachability: MacReachability
    let labeller: Labeller
    private var chatsByID: [ChatID: StoredChat]
    private var replies: [ChatID: Reply] = [:]
    private var subscribers: [UUID: AsyncStream<ChatEvent>.Continuation] = [:]
    /// Approval requests waiting for the user, each with the reply that waits on it.
    private var approvals: [ApprovalID: PendingApproval] = [:]

    private struct PendingApproval {
        let request: ApprovalRequest
        let continuation: CheckedContinuation<ApprovalAnswer, Never>
    }

    private enum ApprovalAnswer {
        case approved, denied, stopped
    }

    private final class Reply: Sendable {
        let messageID: MessageID
        let stopRequested = Mutex(false)
        let conversation = Mutex<Conversation?>(nil)
        let cancelLocal = Mutex<(@Sendable () -> Void)?>(nil)
        init(messageID: MessageID) { self.messageID = messageID }
    }

    // MARK: Opening and closing

    /// Opens the engine: loads chats, opens the kit's working state and registers the providers.
    ///
    /// Replies that were still streaming when the app last stopped are marked ``ReplyFailure/interrupted`` (and can be
    /// retried); their kit runs are aborted rather than resumed.
    public static func open(_ configuration: Configuration) async throws -> ChatEngine {
        let lockedPath = try WorkingStateLock.acquire(configuration.workingState)
        do {
            let credentials: any CredentialStore =
                switch configuration.credentials {
                case .inMemory: InMemoryCredentialStore()
                case .keychain(let service): .keychain(service: service, synchronizable: true)
                }
            // Scripted HTTP providers (OpenRouter, LM Studio) are reached through URLProtocols on a dedicated session.
            let runtime = Self.makeRuntime(openRouter: configuration.openRouter, lmStudio: configuration.lmStudio)
            // No built-in providers: the kit's own OpenRouter provider cannot carry the zero-retention routing.
            let models = Models(credentials: credentials, builtinProviders: false, catalog: nil, runtime: runtime)
            var openRouter: CustomProvider?
            var hasOpenRouterKey = false
            if let settings = configuration.openRouter {
                let key = try await credentials.credential(for: OpenRouter.providerID)?.apiKey
                let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveKey = (trimmed?.isEmpty == false) ? trimmed : nil
                hasOpenRouterKey = effectiveKey != nil && !settings.models.isEmpty
                openRouter = settings.provider(apiKey: effectiveKey)
                try await models.register(openRouter!)
            }
            if let lmStudio = configuration.lmStudio {
                try await models.register(lmStudio.provider())
            }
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
            let settings = Self.kitSettings(lmStudio: configuration.lmStudio)
            let gate = ZeroRetentionGate(registered: openRouter)
            let recorder = AuditRecorder(log: configuration.auditLog, gate: gate)
            let callGuard = CallGuard()
            var extensions = [recorder.extension]
            if !configuration.tools.isEmpty {
                let kitTools = configuration.tools.map { $0.kitTool(guard: callGuard) }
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
                storage, models: models, extensions: extensions, settings: settings)

            var chats: [ChatID: StoredChat] = [:]
            for var chat in try await configuration.store.loadChats() {
                // A chat stored without its taint (by an older build) takes its messages' labels.
                let tainted = chat.summary.raiseTier(to: Self.tier(of: chat.messages))
                var interrupted = false
                for index in chat.messages.indices where chat.messages[index].status == .streaming {
                    chat.messages[index].status = .failed(.interrupted)
                    interrupted = true
                }
                if interrupted || tainted { try await configuration.store.save(chat) }
                if interrupted, let conversation = try await Self.conversation(chat.workingState, in: harness) {
                    try? await conversation.abort()
                }
                chats[chat.summary.id] = chat
            }
            return ChatEngine(
                configuration: configuration, harness: harness, models: models, credentials: credentials,
                gate: gate, recorder: recorder, callGuard: callGuard, chats: chats,
                hasOpenRouterKey: hasOpenRouterKey, lockedPath: lockedPath)
        } catch {
            WorkingStateLock.release(lockedPath)
            throw error
        }
    }

    private init(
        configuration: Configuration, harness: Harness, models: Models, credentials: any CredentialStore,
        gate: ZeroRetentionGate, recorder: AuditRecorder, callGuard: CallGuard,
        chats: [ChatID: StoredChat], hasOpenRouterKey: Bool, lockedPath: String?
    ) {
        self.configuration = configuration
        self.harness = harness
        self.models = models
        self.credentials = credentials
        self.gate = gate
        self.recorder = recorder
        self.callGuard = callGuard
        openRouter = configuration.openRouter
        lmStudio = configuration.lmStudio
        localGemmaModel = configuration.localGemmaModel
        p2ModelOrder = configuration.p2ModelOrder
        hasLMStudio = Mutex(configuration.lmStudio != nil)
        self.hasOpenRouterKey = Mutex(hasOpenRouterKey)
        connectionStatus = Mutex(configuration.connections)
        macReachability = configuration.lmStudio == nil ? .notConfigured : .checking
        for chat in chats.values { callGuard.raise(chat.summary.id, to: chat.summary.tier) }
        chatsByID = chats
        self.lockedPath = lockedPath
        // Every classifier call also lands in the audit log.
        var labelling = configuration.labelling
        let report = labelling.report
        labelling.report = { call in
            await recorder.record(call)
            await report(call)
        }
        labeller = Labeller(labelling)
        callGuard.setOnTaint { [weak self] chat, tier in await self?.taint(chat, to: tier) }
        callGuard.setOnToolCalled { [weak self] chat, name, tier in
            await self?.emitToolCalled(chat: chat, name: name, tier: tier)
        }
    }

    /// Updates which on-device Gemma 4 model is downloaded and ready for routing.
    public func updateLocalGemmaModel(_ model: ModelID?) {
        localGemmaModel = model
    }

    /// Updates the user's preferred Private (P2) model routing order live.
    public func updateP2ModelOrder(_ order: [P2RouteStep]) {
        p2ModelOrder = order.isEmpty ? P2RouteStep.defaultOrder : order
    }

    /// Stores the OpenRouter API key in the engine's credential store (the synced Keychain in the app), or removes
    /// it when `nil`. The key is never kept anywhere else.
    public func setOpenRouterKey(_ key: String?) async throws {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = (trimmed?.isEmpty == false) ? trimmed : nil
        try await credentials.setCredential(effectiveKey.map(Credential.apiKey), for: OpenRouter.providerID)
        let previousGaps = missingSetup
        let hasKey = effectiveKey != nil && !(openRouter?.models.isEmpty ?? true)
        hasOpenRouterKey.withLock { $0 = hasKey }
        if let settings = openRouter {
            try? await models.unregister(OpenRouter.providerID)
            let provider = settings.provider(apiKey: effectiveKey)
            try await models.register(provider)
            gate.update(registered: provider)
        }
        emitSetupStatusIfChanged(from: previousGaps)
    }

    /// Updates the ordered list of OpenRouter models live (no relaunch needed), re-registering the zero-retention
    /// provider with the stored API key.
    public func configureOpenRouterModels(_ newModels: [String]) async throws {
        let cleaned = newModels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let previousGaps = missingSetup
        let updated: OpenRouter
        if let existing = openRouter {
            var copy = existing
            copy.models = cleaned
            updated = copy
        } else {
            updated = OpenRouter(models: cleaned)
        }
        openRouter = updated
        let key = try await credentials.credential(for: OpenRouter.providerID)?.apiKey
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = (trimmed?.isEmpty == false) ? trimmed : nil
        hasOpenRouterKey.withLock { $0 = effectiveKey != nil && !cleaned.isEmpty }
        try? await models.unregister(OpenRouter.providerID)
        let provider = updated.provider(apiKey: effectiveKey)
        try await models.register(provider)
        gate.update(registered: provider)
        emitSetupStatusIfChanged(from: previousGaps)
    }

    /// Updates the connection status of optional read-only tools (Gmail, X) and emits a setup status change if needed.
    public func updateConnections(_ status: ConnectionStatus) {
        let previousGaps = missingSetup
        connectionStatus.withLock { $0 = status }
        emitSetupStatusIfChanged(from: previousGaps)
    }

    /// Probes the configured Mac LM Studio server and updates the reachability state.
    @discardableResult
    public func checkMacReachability() async -> MacReachability {
        guard let lmStudio else {
            updateMacReachability(.notConfigured)
            return .notConfigured
        }
        updateMacReachability(.checking)
        let status = await lmStudio.probe()
        updateMacReachability(status)
        return status
    }

    /// Updates or clears the Mac LM Studio configuration live, re-registering the provider and probing reachability.
    public func configureLMStudio(_ settings: LMStudio?) async throws {
        let previousGaps = missingSetup
        if lmStudio != nil {
            try? await models.unregister(LMStudio.providerID)
        }
        lmStudio = settings
        hasLMStudio.withLock { $0 = settings != nil }
        if let settings {
            try await models.register(settings.provider())
        }
        try? await harness.updateSettings(Self.kitSettings(lmStudio: settings))
        emitSetupStatusIfChanged(from: previousGaps)
        _ = await checkMacReachability()
    }

    private func emitSetupStatusIfChanged(from previous: [SetupGap]) {
        let current = missingSetup
        guard current != previous else { return }
        emit(.setupStatusChanged(current))
    }

    private func updateMacReachability(_ status: MacReachability) {
        guard macReachability != status else { return }
        macReachability = status
        emit(.macReachabilityChanged(status))
    }

    private static func makeRuntime(openRouter: OpenRouter?, lmStudio: LMStudio?) -> Runtime {
        guard openRouter?.fake != nil || lmStudio?.fake != nil else { return .shared }
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        var protocols: [AnyClass] = []
        var headers = sessionConfiguration.httpAdditionalHeaders ?? [:]
        if let fake = openRouter?.fake {
            protocols.append(ScriptedOpenRouterProtocol.self)
            ScriptedOpenRouterProtocol.register(fake)
            headers[ScriptedOpenRouterProtocol.header] = fake.id
        }
        if let fake = lmStudio?.fake {
            protocols.append(ScriptedLMStudioProtocol.self)
            ScriptedLMStudioProtocol.register(fake)
            headers[ScriptedLMStudioProtocol.header] = fake.id
        }
        sessionConfiguration.protocolClasses = protocols
        sessionConfiguration.httpAdditionalHeaders = headers
        return Runtime(configuration: .init(urlSessionConfiguration: sessionConfiguration))
    }

    private static func kitSettings(lmStudio: LMStudio?) -> Settings {
        // The engine owns retrying and falling back, so the kit must surface a failed call at once.
        // Partial replies commit (and so stream to views) every 50 ms. An on-device (8K), Mac or PCC (32K) context
        // overflow must fail the call, so the router escalates to a bigger model, rather than have the kit compact
        // the history away.
        let noCompaction = Settings.Compaction(enabled: false)
        var overrides: [ModelRef: Settings.Compaction] = [
            .appleOnDevice: noCompaction,
            .applePrivateCloudCompute: noCompaction,
        ]
        if let lmStudio {
            overrides[ModelRef(provider: LMStudio.providerID, modelId: lmStudio.model)] = noCompaction
        }
        return Settings(
            stream: Settings.Stream(maxRetries: 0), retry: Settings.Retry(enabled: false),
            compaction: Settings.Compaction(modelOverrides: overrides),
            progress: Settings.Progress(partialInterval: .milliseconds(50)))
    }

    /// Stops every reply, closes the kit's working state and ends every event stream.
    public func close() async throws {
        for chat in Array(replies.keys) { try await stop(in: chat) }
        try await harness.close()
        WorkingStateLock.release(lockedPath)
        for continuation in subscribers.values { continuation.finish() }
        subscribers = [:]
    }

    // MARK: Events and reads

    /// A stream of every change from now on. It starts with the current chat list.
    public func events() -> AsyncStream<ChatEvent> {
        let (stream, continuation) = AsyncStream<ChatEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(.chatListChanged(chats()))
        continuation.yield(.macReachabilityChanged(macReachability))
        continuation.yield(.setupStatusChanged(missingSetup))
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    func emit(_ event: ChatEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    /// Every chat, newest first.
    public func chats() -> [ChatSummary] {
        chatsByID.values.map(\.summary).filter { !$0.isArchived }.sorted {
            ($0.updatedAt, $0.createdAt, $0.id.rawValue) > ($1.updatedAt, $1.createdAt, $1.id.rawValue)
        }
    }

    /// Forks a conversation after an inbuilt on-device reply, archiving the original chat on record in storage and
    /// re-sending the last user prompt to the Mac LM Studio model in the new forked chat.
    public func forkToMac(in chat: ChatID) async throws -> ChatSummary {
        var original = try stored(chat)
        guard replies[chat] == nil else { throw ChatEngineError.replyInProgress(chat) }
        guard let lmStudio else {
            throw NSError(
                domain: "Zwei.ChatEngine", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Mac · LM Studio is not configured in Settings."])
        }
        guard let lastUserIndex = original.messages.lastIndex(where: { $0.role == .user }) else {
            throw ChatEngineError.nothingToRetry(chat)
        }

        // Keep the original conversation (including the inbuilt model's answer) intact in backend storage,
        // marked archived so only the forked conversation shows in the UI.
        original.summary.isArchived = true
        try await save(original)

        let now = Date()
        let forkedID = ChatID()
        let copiedMessages: [ChatMessage] = original.messages[...lastUserIndex].map { msg in
            ChatMessage(
                id: MessageID(),
                chatID: forkedID,
                role: msg.role,
                text: msg.text,
                label: msg.label,
                author: msg.author,
                status: msg.status,
                createdAt: msg.createdAt,
                toolResults: msg.toolResults,
                citations: msg.citations
            )
        }
        let forkedSummary = ChatSummary(
            id: forkedID,
            title: original.summary.title,
            createdAt: original.summary.createdAt,
            updatedAt: now,
            tier: original.summary.tier
        )
        let forked = StoredChat(summary: forkedSummary, messages: copiedMessages)
        try await save(forked)
        emit(.chatListChanged(chats()))

        if let lastPrompt = copiedMessages.last {
            try await startReply(
                in: forkedID,
                prompt: lastPrompt,
                replacing: nil,
                action: .send,
                preferredModel: .lmStudio(lmStudio.model)
            )
        }
        return forkedSummary
    }

    /// A chat's messages, oldest first.
    public func messages(in chat: ChatID) throws -> [ChatMessage] {
        try stored(chat).messages
    }

    /// Reloads chats from the store, picking up what other devices changed (a synced store pulls their changes when
    /// it loads). New and changed messages arrive as ``ChatEvent/messageAdded(_:)`` and
    /// ``ChatEvent/messageUpdated(_:)``, chats gone from the store as ``ChatEvent/chatDeleted(_:)``.
    ///
    /// Call it when the app comes to the foreground or the cloud says something changed. A reply still being written
    /// here keeps its text; it settles as usual.
    public func refresh() async throws {
        let loaded = Dictionary(uniqueKeysWithValues: try await configuration.store.loadChats().map { ($0.summary.id, $0) })
        var changed = false
        for id in Array(chatsByID.keys) where loaded[id] == nil && replies[id] == nil {
            chatsByID[id] = nil
            emit(.chatDeleted(id))
            changed = true
        }
        for (id, var chat) in loaded {
            let current = chatsByID[id]
            if let reply = replies[id], let writing = current?.messages.first(where: { $0.id == reply.messageID }) {
                if let index = chat.messages.firstIndex(where: { $0.id == writing.id }) {
                    chat.messages[index] = writing
                } else {
                    chat.messages.append(writing)
                }
            }
            // Nothing from the store lowers a chat's tier: it keeps the highest of this copy, the store's copy and
            // the labels of its messages.
            chat.summary.raiseTier(to: max(current?.summary.tier ?? .p0, Self.tier(of: chat.messages)))
            guard chat != current else { continue }
            chatsByID[id] = chat
            callGuard.raise(id, to: chat.summary.tier)
            changed = true
            if let current, chat.summary.tier > current.summary.tier {
                emit(.chatTierRaised(id, chat.summary.tier))
            }
            let before = Dictionary(uniqueKeysWithValues: (current?.messages ?? []).map { ($0.id, $0) })
            for message in chat.messages {
                switch before[message.id] {
                case nil: emit(.messageAdded(message))
                case let old? where old != message: emit(.messageUpdated(message))
                default: break
                }
            }
        }
        if changed { emit(.chatListChanged(chats())) }
    }

    // MARK: Chat intents

    /// Starts an empty chat. Its title comes from its first message unless one is given.
    @discardableResult
    public func newChat(title: String? = nil) async throws -> ChatSummary {
        let summary = ChatSummary(title: title ?? Self.untitled, createdAt: Date())
        try await save(StoredChat(summary: summary))
        emit(.chatListChanged(chats()))
        return summary
    }

    public func rename(_ chat: ChatID, to title: String) async throws {
        var stored = try stored(chat)
        stored.summary.title = title
        stored.summary.updatedAt = Date()
        try await save(stored)
        emit(.chatListChanged(chats()))
    }

    /// Deletes a chat and its messages, stopping its reply first.
    public func delete(_ chat: ChatID) async throws {
        let stored = try stored(chat)
        if replies[chat] != nil { try await stop(in: chat) }
        try await configuration.store.delete(chat)
        chatsByID[chat] = nil
        _ = stored
        emit(.chatDeleted(chat))
        emit(.chatListChanged(chats()))
    }

    // MARK: Message intents

    /// Sends the user's message with its privacy label and starts the reply. Returns once both messages exist; the
    /// reply streams on ``events()``.
    ///
    /// The label is raised to P2 when ``PrivacyRules`` match. The labels and the user's flips are kept as a
    /// ``TrainingExample``.
    ///
    /// - Throws: ``ChatEngineError/replyInProgress(_:)`` while the chat's previous reply is still being written.
    @discardableResult
    public func send(
        _ text: String, label: Tier, preferredModel: ModelID? = nil, in chat: ChatID
    ) async throws -> ChatMessage {
        var stored = try stored(chat)
        guard replies[chat] == nil else { throw ChatEngineError.replyInProgress(chat) }
        let now = Date()
        let id = MessageID()
        let label = await labeller.labelForSending(text, asked: label, message: id, in: chat, at: now)
        let message = ChatMessage(
            id: id, chatID: chat, role: .user, text: text, label: label, status: .complete, createdAt: now)
        stored.messages.append(message)
        stored.summary.updatedAt = now
        // The label already holds the rules' hits; a P2 message taints the chat for good.
        let tainted = stored.summary.raiseTier(to: label)
        if stored.summary.title == Self.untitled, stored.messages.count == 1 {
            stored.summary.title = Self.title(from: text)
        }
        try await save(stored)
        emit(.messageAdded(message))
        if tainted { emit(.chatTierRaised(chat, stored.summary.tier)) }
        emit(.chatListChanged(chats()))
        try await startReply(in: chat, prompt: message, replacing: nil, action: .send, preferredModel: preferredModel)
        return message
    }

    /// Stops the chat's reply. The text written so far stays, and the reply settles as ``MessageStatus/stopped``.
    /// Does nothing when no reply is in flight.
    public func stop(in chat: ChatID) async throws {
        guard let reply = replies[chat] else { return }
        reply.stopRequested.withLock { $0 = true }
        // A reply waiting for approval stops without sending anything.
        for (id, pending) in approvals where pending.request.chatID == chat { answer(id, with: .stopped) }
        if let cancelLocal = reply.cancelLocal.withLock({ $0 }) {
            cancelLocal()
        }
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
        try await startReply(in: chat, prompt: prompt, replacing: last, action: .send)
    }

    /// Asks the chat's last user message again of a stronger model (OpenRouter, for P0 and P1), replacing the
    /// chat's last answer. The new reply's author shows which model answered.
    ///
    /// - Throws: ``ChatEngineError/nothingToAskAgain(_:)`` unless the chat ends with a settled reply, and
    ///   ``ChatEngineError/noStrongerModel(_:)`` when routing has no stronger model for it (a P2 message, or no
    ///   OpenRouter models); the answer is then left as it was.
    public func askStronger(in chat: ChatID) async throws {
        let stored = try stored(chat)
        guard replies[chat] == nil else { throw ChatEngineError.replyInProgress(chat) }
        guard let last = stored.messages.last, last.role == .assistant, last.status != .streaming,
            let prompt = stored.messages.last(where: { $0.role == .user })
        else { throw ChatEngineError.nothingToAskAgain(chat) }
        guard case .call = route(in: chat, after: [], action: .askStronger) else {
            throw ChatEngineError.noStrongerModel(chat)
        }
        try await startReply(in: chat, prompt: prompt, replacing: last, action: .askStronger)
    }

    /// Approves the one call an approval card asked about. The waiting reply makes that call, and only that one: a
    /// later call to OpenRouter in this chat asks again.
    ///
    /// - Throws: ``ChatEngineError/noPendingApproval(_:)`` when no reply waits for it (answered already, or stopped).
    public func approve(_ approval: ApprovalID) throws {
        guard approvals[approval] != nil else { throw ChatEngineError.noPendingApproval(approval) }
        answer(approval, with: .approved)
    }

    /// Denies the call an approval card asked about. Nothing is sent; the reply ends as
    /// ``ReplyFailure/approvalDenied``.
    ///
    /// - Throws: ``ChatEngineError/noPendingApproval(_:)`` when no reply waits for it (answered already, or stopped).
    public func deny(_ approval: ApprovalID) throws {
        guard approvals[approval] != nil else { throw ChatEngineError.noPendingApproval(approval) }
        answer(approval, with: .denied)
    }

    /// The approval requests waiting for an answer, for a view that subscribes late.
    public func pendingApprovals() -> [ApprovalRequest] { approvals.values.map(\.request) }

    private func answer(_ approval: ApprovalID, with answer: ApprovalAnswer) {
        guard let pending = approvals.removeValue(forKey: approval) else { return }
        emit(.approvalEnded(approval))
        pending.continuation.resume(returning: answer)
    }

    /// What is not set up, and so how routing or tools fall back. Empty when everything is configured.
    public nonisolated var missingSetup: [SetupGap] {
        var gaps: [SetupGap] = []
        if case .byTier(.missingEntitlement) = configuration.routing {
            gaps.append(.privateCloudComputeNotEntitled)
        }
        if case .byTier = configuration.routing, !hasLMStudio.withLock({ $0 }) {
            gaps.append(.macModelNotConfigured)
        }
        if case .byTier = configuration.routing, !hasOpenRouterKey.withLock({ $0 }) {
            gaps.append(.openRouterKeyMissing)
        }
        let connections = connectionStatus.withLock { $0 }
        if !connections.gmailConnected {
            gaps.append(.gmailNotConnected)
        }
        if !connections.xConnected {
            gaps.append(.xNotConnected)
        }
        return gaps
    }

    // MARK: Replies

    /// The next model for a reply in `chat`, given the calls that already failed and the model the user approved,
    /// if any. Routing goes by the chat's tier, which already holds the prompt's label.
    private func route(
        in chat: ChatID, after failures: [Router.Failure], action: Router.Action, approved: ModelID? = nil,
        macModel: String? = nil, preferredModel: ModelID? = nil
    ) -> Router.Route {
        switch configuration.routing {
        case .pinned(let model):
            return failures.isEmpty ? .call(model) : .stop
        case .byTier(let access):
            let openRouterModels = hasOpenRouterKey.withLock({ $0 }) ? (openRouter?.models ?? []) : []
            return Router.next(
                Router.Request(
                    tier: tier(of: chat), failures: failures, action: action,
                    availability: Router.Availability(
                        privateCloudCompute: access == .entitled,
                        localGemmaModel: configuration.localRunner != nil ? localGemmaModel : nil,
                        macModel: macModel,
                        openRouterModels: openRouterModels,
                        p2Order: p2ModelOrder),
                    approved: approved,
                    preferredModel: preferredModel))
        }
    }

    /// Probes the Mac's LM Studio server when a P2 reply has failed on-device and has not tried the Mac yet, or when
    /// the user explicitly selected the Mac model.
    private func macModelForRoute(
        in chat: ChatID, after failures: [Router.Failure], preferredModel: ModelID? = nil
    ) async -> String? {
        guard let lmStudio,
            !failures.contains(where: { $0.model.provider == ModelID.lmStudioProvider })
        else { return nil }
        let explicitMac = preferredModel?.provider == ModelID.lmStudioProvider
        let p2MacEligible =
            tier(of: chat) == .p2
            && (failures.contains(where: { $0.model == .appleOnDevice || $0.model.provider == ModelID.localProvider })
                || p2ModelOrder.first == .macLMStudio)
        guard explicitMac || p2MacEligible else { return nil }
        let status = await checkMacReachability()
        return status == .reachable ? lmStudio.model : nil
    }

    /// The chat's tier; a chat the engine does not know counts as the most private.
    private func tier(of chat: ChatID) -> Tier { chatsByID[chat]?.summary.tier ?? .p2 }

    /// The highest label among a chat's messages. A user message without a label counts as the most private.
    private static func tier(of messages: [ChatMessage]) -> Tier {
        messages.filter { $0.role == .user }.map { $0.label ?? .p2 }.max() ?? .p0
    }

    private func startReply(
        in chat: ChatID, prompt: ChatMessage, replacing previous: ChatMessage?, action: Router.Action,
        preferredModel: ModelID? = nil
    ) async throws {
        var stored = try stored(chat)
        let initialMacModel =
            (preferredModel?.provider == ModelID.lmStudioProvider
                || (tier(of: chat) == .p2 && p2ModelOrder.first == .macLMStudio))
            ? await macModelForRoute(in: chat, after: [], preferredModel: preferredModel)
            : nil
        let first = route(
            in: chat, after: [], action: action, macModel: initialMacModel, preferredModel: preferredModel)
        let initialModel: ModelID? =
            switch first {
            case .call(let model): model
            case .requestApproval(let candidate): candidate
            case .stop: nil
            }
        var message: ChatMessage
        if var previous {
            previous.text = ""
            previous.status = .streaming
            previous.author = initialModel
            message = previous
            stored.messages[stored.messages.count - 1] = message
        } else {
            message = ChatMessage(
                chatID: chat, role: .assistant, text: "", author: initialModel, status: .streaming, createdAt: Date())
            stored.messages.append(message)
        }
        let reply = Reply(messageID: message.id)
        replies[chat] = reply
        try await save(stored)
        if previous == nil { emit(.messageAdded(message)) } else { emit(.messageUpdated(message)) }

        switch first {
        case .stop:
            await settle(chat, reply: reply, outcome: .refused(.noModelAvailable))
        case .requestApproval(let candidate):
            let fresh = previous != nil
            Task {
                switch await self.askApproval(of: candidate, for: prompt, in: chat, reply: reply) {
                case .approved:
                    let call = await self.call(
                        candidate, with: prompt, in: chat, freshConversation: fresh, for: reply, approved: true)
                    await self.finish(
                        chat, reply: reply, prompt: prompt, action: action, preferredModel: preferredModel,
                        model: candidate, first: call)
                case .denied:
                    await self.settle(chat, reply: reply, outcome: .refused(.approvalDenied))
                case .stopped:
                    await self.settle(chat, reply: reply, outcome: .failed("Stopped"))
                }
            }
        case .call(let model):
            // The first call is submitted before this returns; the reply then streams, and settles, in the background.
            let call = await call(model, with: prompt, in: chat, freshConversation: previous != nil, for: reply)
            Task {
                await self.finish(
                    chat, reply: reply, prompt: prompt, action: action, preferredModel: preferredModel,
                    model: model, first: call)
            }
        }
    }

    /// One model call for a reply: submitted, or refused or failed before anything was sent.
    private enum Call {
        case submitted(Submission, AgentEventStream)
        case local([LocalChatTurn])
        case settled(Outcome)
    }

    private static let localSystemPrompt =
        "You are Zwei, a helpful, concise private assistant running directly on the user's device. When tools are provided (such as X, Gmail, or GitHub), call them whenever the user asks about live posts, emails, repositories, issues, or notifications."

    /// Submits the reply's prompt to `model`, in the chat's working conversation or, with `freshConversation`, in a
    /// fork without the last prompt (so it is never in the transcript twice). `approved` says the user approved
    /// this one call (a P2 chat's call to OpenRouter).
    private func call(
        _ model: ModelID, with prompt: ChatMessage, in chat: ChatID, freshConversation: Bool, for reply: Reply,
        approved: Bool = false
    ) async -> Call {
        guard gate.permits(model) else { return .settled(.refused(.zeroRetentionRequired)) }
        // The router never sends P2 to OpenRouter unapproved; this holds even if it did.
        guard CallGuard.permits(model, tier: tier(of: chat), approved: approved) else {
            return .settled(.refused(.approvalDenied))
        }
        if model.provider == ModelID.localProvider {
            guard configuration.localRunner != nil else {
                return .settled(.failed("Local Gemma model runner is not configured."))
            }
            let storedMessages = chatsByID[chat]?.messages ?? []
            var turns: [LocalChatTurn] = []
            for message in storedMessages where message.id != reply.messageID && message.status != .streaming {
                if !message.text.isEmpty {
                    turns.append(LocalChatTurn(chatRole: message.role, text: message.text))
                }
            }
            if turns.last?.role != .user || turns.last?.text != prompt.text {
                turns.append(LocalChatTurn(role: .user, text: prompt.text))
            }
            return .local(turns)
        }
        do {
            let conversation = try await workingConversation(for: chat, model: model, retrying: freshConversation)
            reply.conversation.withLock { $0 = conversation }
            // The chat's tier, for the audit log: what the model is sent is as private as the whole chat.
            recorder.expect(conversation.id, tier: tier(of: chat), kind: .chat)
            callGuard.expect(conversation.id, chat: chat, requestID: reply.messageID, model: model, approved: approved)
            let events = try await harness.watchEvents(conversation.id)
            return .submitted(try await conversation.submit(prompt.text, whenBusy: .reject), events)
        } catch {
            return .settled(.failed(String(describing: error)))
        }
    }

    /// Streams the reply's calls until one settles it, then settles the reply.
    ///
    /// After each failed call the router picks the next model (PCC's failures escalate to OpenRouter, a rate-limited
    /// OpenRouter model hands over to the next on the list); a spending-limit refusal ends the reply at once.
    private func finish(
        _ chat: ChatID, reply: Reply, prompt: ChatMessage, action: Router.Action,
        preferredModel: ModelID? = nil, model first: ModelID, first call: Call
    ) async {
        var model = first
        var call = call
        var failures: [Router.Failure] = []
        // The model the user approved for the next call; it covers that call only.
        var approved: ModelID?
        while true {
            var outcome: Outcome
            switch call {
            case .settled(let settled):
                outcome = settled
            case .submitted(let submission, let events):
                let messageID = reply.messageID
                let timeout =
                    model.provider == ModelID.lmStudioProvider
                    ? (lmStudio?.callTimeout ?? configuration.callTimeout)
                    : configuration.callTimeout
                outcome = await Self.drive(
                    submission, events: events, harness: harness, timeout: timeout
                ) { text in await self.showProgress(text, of: messageID, in: chat) }
            case .local(let turns):
                let messageID = reply.messageID
                outcome = await driveLocal(turns, model: model, messageID: messageID, in: chat, reply: reply)
            }
            if let conversation = reply.conversation.withLock({ $0 }), callGuard.takeCutOff(conversation.id) {
                // A tool result made the chat too private for this model: route again at the new tier.
                outcome = .failed(CallGuard.refusal)
            }
            if let reason = Self.failureReason(outcome, of: model), !reply.stopRequested.withLock({ $0 }) {
                if reason == .spendingLimit, case .failed(let detail) = outcome {
                    outcome = .refused(.spendingLimit(detail))
                }
                if model.provider == ModelID.lmStudioProvider, reason == .timedOut {
                    updateMacReachability(.unreachable)
                }
                failures.append(Router.Failure(model: model, reason: reason))
                approved = nil
                let macModel = await macModelForRoute(in: chat, after: failures, preferredModel: preferredModel)
                var route = route(
                    in: chat, after: failures, action: action, macModel: macModel, preferredModel: preferredModel)
                if case .requestApproval(let candidate) = route {
                    switch await askApproval(of: candidate, for: prompt, in: chat, reply: reply) {
                    case .approved:
                        // The approval covers this one call: once made, the model is among the failures or the
                        // reply has settled.
                        approved = candidate
                        route = self.route(
                            in: chat, after: failures, action: action, approved: candidate,
                            preferredModel: preferredModel)
                    case .denied:
                        outcome = .refused(.approvalDenied)
                        route = .stop
                    case .stopped:
                        route = .stop
                    }
                }
                if case .call(let next) = route {
                    if case .timedOut = outcome, let abandoned = reply.conversation.withLock({ $0 }) {
                        Task { try? await abandoned.abort() }
                    }
                    model = next
                    showAuthor(next, of: reply.messageID, in: chat)
                    call = await self.call(
                        next, with: prompt, in: chat, freshConversation: true, for: reply, approved: next == approved)
                    continue
                }
            }
            await settle(chat, reply: reply, outcome: outcome)
            return
        }
    }

    private func driveLocal(
        _ initialTurns: [LocalChatTurn],
        model: ModelID,
        messageID: MessageID,
        in chat: ChatID,
        reply: Reply
    ) async -> Outcome {
        guard let runner = configuration.localRunner else {
            return .failed("Local Gemma model runner is not configured.")
        }
        let toolSpecs = configuration.tools.map {
            LocalToolSpec(name: $0.name, description: $0.description, parameters: $0.parameters)
        }
        let tools = configuration.tools
        let timeout = configuration.callTimeout
        let lastProgress = Mutex(ContinuousClock.now)
        let started = ContinuousClock.now
        let tokenCounts = Mutex((in: 0, out: 0))

        let (stopSignal, stopContinuation) = AsyncStream.makeStream(of: Void.self)
        reply.cancelLocal.withLock { $0 = { stopContinuation.finish() } }
        if reply.stopRequested.withLock({ $0 }) {
            stopContinuation.finish()
        }
        defer {
            reply.cancelLocal.withLock { $0 = nil }
            stopContinuation.finish()
        }

        let outcome: Outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                var turns = initialTurns
                let maxToolRounds = 5
                do {
                    for round in 0...maxToolRounds {
                        try Task.checkCancellation()
                        var accumulated = ""
                        var pendingToolCalls: [(name: String, arguments: [String: String])] = []
                        let stream = runner.stream(
                            model: model,
                            systemPrompt: Self.localSystemPrompt,
                            messages: turns,
                            tools: round < maxToolRounds ? toolSpecs : []
                        )
                        for try await event in stream {
                            try Task.checkCancellation()
                            lastProgress.withLock { $0 = .now }
                            if reply.stopRequested.withLock({ $0 }) {
                                return .failed("Stopped")
                            }
                            switch event {
                            case .delta(let chunk):
                                accumulated += chunk
                                await self.showProgress(accumulated, of: messageID, in: chat)
                            case .toolCall(let name, let arguments):
                                pendingToolCalls.append((name, arguments))
                            case .completed(let input, let output):
                                tokenCounts.withLock {
                                    $0.in += input
                                    $0.out += output
                                }
                            }
                        }

                        try Task.checkCancellation()
                        if pendingToolCalls.isEmpty {
                            return .answered(text: accumulated, author: model)
                        }

                        if !accumulated.isEmpty {
                            turns.append(LocalChatTurn(role: .assistant, text: accumulated))
                        }
                        for call in pendingToolCalls {
                            try Task.checkCancellation()
                            lastProgress.withLock { $0 = .now }
                            if reply.stopRequested.withLock({ $0 }) { return .failed("Stopped") }
                            if let tool = tools.first(where: { $0.name == call.name }) {
                                await self.taint(chat, to: tool.outputTier)
                                await self.emitToolCalled(chat: chat, name: tool.name, tier: tool.outputTier)
                                let context = ToolContext(requestID: messageID, chatID: chat)
                                let resultText: String
                                do {
                                    resultText = try await tool.execute(call.arguments, context).text
                                } catch is CancellationError {
                                    return .failed("Stopped")
                                } catch {
                                    resultText = "Tool error: \(error.localizedDescription)"
                                }
                                lastProgress.withLock { $0 = .now }
                                turns.append(LocalChatTurn(role: .tool(name: tool.name), text: resultText))
                            } else {
                                turns.append(
                                    LocalChatTurn(role: .tool(name: call.name), text: "Unknown tool '\(call.name)'."))
                            }
                        }
                    }
                    return .answered(text: "", author: model)
                } catch is CancellationError {
                    return nil
                } catch {
                    return .failed(error.localizedDescription)
                }
            }

            // Stop signal: wakes immediately when stop(in:) is called, even if the local stream is stalled.
            group.addTask {
                for await _ in stopSignal {}
                return Task.isCancelled ? nil : .failed("Stopped")
            }

            // Watchdog: bounds how long a stalled local model call can stay in flight.
            group.addTask {
                let tick = min(timeout.idle / 4, .milliseconds(250))
                while !Task.isCancelled {
                    try? await Task.sleep(for: tick)
                    if Task.isCancelled { return nil }
                    let now = ContinuousClock.now
                    if now - lastProgress.withLock({ $0 }) > timeout.idle || now - started > timeout.total {
                        return .timedOut
                    }
                }
                return nil
            }

            var result: Outcome = .failed("The reply ended without an answer")
            for await candidate in group {
                if let candidate {
                    result = candidate
                    break
                }
            }
            group.cancelAll()
            return result
        }

        let (tokensIn, tokensOut) = tokenCounts.withLock { ($0.in, $0.out) }
        let succeeded: Bool =
            if case .answered = outcome { true } else { false }
        try? await configuration.auditLog.append(
            AuditRecord(
                time: Date(), tier: tier(of: chat), kind: .chat, model: model, zeroRetention: true,
                tokensIn: tokensIn, tokensOut: tokensOut, succeeded: succeeded))
        return outcome
    }

    /// A tool result raised the chat to `tier`: store it and tell views.
    private func taint(_ chat: ChatID, to tier: Tier) async {
        guard var stored = chatsByID[chat], stored.summary.raiseTier(to: tier) else { return }
        try? await save(stored)
        emit(.chatTierRaised(chat, stored.summary.tier))
        emit(.chatListChanged(chats()))
    }

    private func emitToolCalled(chat: ChatID, name: String, tier: Tier) {
        emit(.toolCalled(chat: chat, name: name, tier: tier))
    }

    /// Shows the approval card for a call to `model` and waits for the user's answer, or for the reply to stop.
    private func askApproval(
        of model: ModelID, for prompt: ChatMessage, in chat: ChatID, reply: Reply
    ) async -> ApprovalAnswer {
        guard !reply.stopRequested.withLock({ $0 }), let stored = chatsByID[chat] else { return .stopped }
        let transcript = await approvalTranscript(for: prompt, in: stored)
        let request = ApprovalRequest(
            chatID: chat, messageID: reply.messageID, model: model, transcript: transcript)
        return await withCheckedContinuation { continuation in
            approvals[request.id] = PendingApproval(request: request, continuation: continuation)
            emit(.approvalRequested(request))
        }
    }

    /// Builds the exact transcript (turns and tool results in context, plus the prompt) that an approved OpenRouter
    /// call would send.
    private func approvalTranscript(for prompt: ChatMessage, in stored: StoredChat) async -> [ApprovalRequest.Turn] {
        if let existing = try? await Self.conversation(stored.workingState, in: harness),
            let view = try? await existing.view()
        {
            let entries = view.entries
            let prefix: ArraySlice<Entry> =
                if let lastUser = entries.lastIndex(where: { $0.kind == .user }) {
                    entries[..<lastUser]
                } else {
                    entries[...]
                }
            var turns: [ApprovalRequest.Turn] = []
            for entry in prefix {
                if let toolResult = entry.toolResult {
                    turns.append(ApprovalRequest.Turn(role: .tool(name: toolResult.toolName), text: entry.text))
                } else if case .object(let data)? = entry.data,
                    let name = data["zweiToolName"]?.stringValue,
                    let text = data["zweiToolText"]?.stringValue
                {
                    turns.append(ApprovalRequest.Turn(role: .tool(name: name), text: text))
                } else if let user = entry.userMessage {
                    turns.append(ApprovalRequest.Turn(role: .user, text: user.text))
                } else if let assistant = entry.assistantMessage {
                    if !assistant.text.isEmpty {
                        turns.append(ApprovalRequest.Turn(role: .assistant, text: assistant.text))
                    }
                }
            }
            turns.append(ApprovalRequest.Turn(role: .user, text: prompt.text))
            return turns
        }
        var turns: [ApprovalRequest.Turn] = []
        for message in Self.answeredTurns(before: stored.messages) {
            switch message.role {
            case .user:
                turns.append(ApprovalRequest.Turn(role: .user, text: message.text))
            case .assistant:
                for result in message.toolResults {
                    turns.append(ApprovalRequest.Turn(role: .tool(name: result.toolName), text: result.text))
                }
                turns.append(ApprovalRequest.Turn(role: .assistant, text: message.text))
            }
        }
        turns.append(ApprovalRequest.Turn(role: .user, text: prompt.text))
        return turns
    }

    /// How a call failed, for the router; `nil` when it answered or was refused before it was sent.
    private static func failureReason(_ outcome: Outcome, of model: ModelID) -> Router.Failure.Reason? {
        switch outcome {
        case .answered, .refused: return nil
        case .timedOut: return .timedOut
        case .failed(let detail) where detail.contains(CallGuard.refusal): return .tierRose
        case .failed(let detail) where model.provider == ModelID.openRouterProvider:
            switch OpenRouter.classify(detail) {
            case .rateLimited: return .rateLimited
            case .spendingLimit: return .spendingLimit
            case .other: return .error
            }
        case .failed(let detail):
            // The kit's wording for Apple's errors (FoundationModelsProvider's `message(for:)`).
            if detail.localizedCaseInsensitiveContains("quota limit reached") { return .quotaReached }
            if detail.localizedCaseInsensitiveContains("exceeds the context window") { return .contextOverflow }
            return .error
        }
    }

    /// Shows that a different model is now writing the reply.
    private func showAuthor(_ model: ModelID, of message: MessageID, in chat: ChatID) {
        guard var stored = chatsByID[chat], let index = stored.messages.lastIndex(where: { $0.id == message }) else {
            return
        }
        stored.messages[index].author = model
        stored.messages[index].text = ""
        chatsByID[chat] = stored
        emit(.messageUpdated(stored.messages[index]))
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
                let captured = callGuard.takeResults(conversation.id)
                message.toolResults = captured.results
                message.citations = captured.citations
            }
        case _ where stopped:
            message.status = .stopped
        case .timedOut:
            message.status = .failed(.timedOut)
        case .failed(let detail):
            message.status = .failed(.providerError(detail))
        case .refused(let failure):
            message.status = .failed(failure)
        }
        stored.messages[index] = message
        stored.summary.updatedAt = max(stored.summary.updatedAt, Date())
        try? await save(stored)
        emit(.messageUpdated(message))
        emit(.chatListChanged(chats()))
    }

    // MARK: Driving one provider call

    enum Outcome: Sendable {
        case answered(text: String, author: ModelID?)
        case failed(String)
        case timedOut
        /// Ended with a failure of Zwei's own, such as a call the zero-retention gate refused.
        case refused(ReplyFailure)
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
        var stored = try stored(chat)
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
        stored.workingState = String(conversation.id.rawValue)
        try await save(stored)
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

    private func save(_ chat: StoredChat) async throws {
        callGuard.raise(chat.summary.id, to: chat.summary.tier)
        chatsByID[chat.summary.id] = chat
        try await configuration.store.save(chat)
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
