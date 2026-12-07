import Foundation
import PiDurableKit
import Synchronization
import ZweiConnectors
import ZweiDomain
import ZweiLocalModel
import ZweiMemory
import ZweiSource

/// Runs Turns: your message in, Zwei's reply out, both as Source entries. Views send it intents and fold its
/// ``TurnEvent`` stream onto a window of Source; nothing else in Zwei talks to PiDurableKit.
///
/// Intents: ``send(_:)``, ``stop()`` and ``retry()``. Reads: ``source``, ``inFlight`` and ``missingSetup``. Changes
/// arrive on ``events()``.
///
/// **Source and the kit** (ADR 0002). Source is canonical. The kit's conversation is this device's scratch: before
/// each Turn the runner feeds it the Source entries it has not seen, and rebuilds it from Source whenever it cannot
/// be trusted (none yet, lost, or an entry synced in before ones it already holds). Its id and how far it has been
/// fed are kept in Source's per-device values, never synced.
///
/// **Turns.** One at a time on this device. A Turn runs on the kit's durable agent loop under a per-call watchdog
/// (``CallTimeout``). The reply streams as ``TurnEvent/replyDelta(message:_:)`` and is written to Source only when
/// the Turn ends: completed, stopped or failed. Retry writes a new reply to the same message; the Chat shows the
/// newest (``ChatTimeline``).
public actor TurnRunner {
    public struct Configuration: Sendable {
        /// The model providers the runner registers with the kit.
        public enum Providers: Sendable {
            /// Gemini on a paid AI Studio key, through the kit's built-in Google adapter (`baseURL` for tests).
            case gemini(apiKey: String, baseURL: URL = GeminiProvider.defaultBaseURL)
            /// Fakes for tests and previews.
            case scripted([ScriptedProvider])
        }

        /// Source on this device. The kit's working state goes in the same file, under ``SourceStore/kitTablePrefix``.
        public var source: SourceStore
        /// Topic notes and Core for the Reader's starting context and recall tools. Empty until the Writer lands (#56).
        public var notes: any NoteStore
        public var providers: Providers
        /// Chooses which Brain runs each unforced Turn. Defaults to ``Decision1Router`` for `.gemini` providers and
        /// ``FixedBrainRouter`` (Hydrogen) for `.scripted` providers.
        public var router: (any BrainRouter)?
        public var callTimeout: CallTimeout
        /// Backoff before retrying a rate-limited (429) provider call.
        public var retryDelay: Duration
        /// The tools the model may call.
        public var tools: [ChatTool]
        /// Initial connection state of external read-only tools (Gmail, X), reflected in ``TurnRunner/missingSetup``.
        public var connections: ConnectionStatus
        /// Activity store for recording every Gemini, Routing and connector Call (no content).
        public var activity: ActivityStore?
        /// Monthly Budget in USD, checked at 80% to write at most one Post per month. Never stops or refuses work.
        public var monthlyBudgetUSD: (@Sendable () -> Double?)?
        /// Working context policy: Core placement (A/B), warm context limit (~128K), keep-recent tail (~16K) and
        /// cache-idle threshold (~60 min).
        public var workingContext: WorkingContextPolicy
        /// Returns the Writer's current Source cursor; compaction drops only what this cursor has passed.
        public var writerCursor: (@Sendable () async -> ZweiDomain.EntryID?)?
        /// Optional hook run just before compaction so the Writer can process new Source entries first (§2.4).
        public var prepareForCompaction: (@Sendable () async -> Void)?
        /// Registry of Write tools and clients across Gmail, Calendar, GitHub and X.
        public var writeRegistry: WriteToolRegistry?
        /// CloudKit database used to claim Proposals across devices (`.ifServerRecordUnchanged`).
        public var proposalCloud: (any MemoryCloudDatabase)?
        /// Clock for Undo expiry windows, Proposal claim timestamps, cache-idle cold detection and the current time
        /// each Turn's message carries.
        public var clock: @Sendable () -> Date
        /// The time zone each Turn's message gives the current time in (the device's by default).
        public var timeZone: TimeZone
        /// The model on this device that runs Private Turns (``sendPrivately(_:)``), if any.
        public var localModel: (any LocalModelRuntime)?
        /// Optional fetcher used to prefetch URLs mentioned in a user's prompt on non-Private Turns.
        public var urlFetcher: URLFetcher?

        public init(
            source: SourceStore, notes: any NoteStore = EmptyNoteStore(), providers: Providers,
            router: (any BrainRouter)? = nil, callTimeout: CallTimeout = .standard,
            retryDelay: Duration = .milliseconds(500), tools: [ChatTool] = [],
            connections: ConnectionStatus = ConnectionStatus(),
            activity: ActivityStore? = nil,
            monthlyBudgetUSD: (@Sendable () -> Double?)? = nil,
            workingContext: WorkingContextPolicy = WorkingContextPolicy(),
            writerCursor: (@Sendable () async -> ZweiDomain.EntryID?)? = nil,
            prepareForCompaction: (@Sendable () async -> Void)? = nil,
            writeRegistry: WriteToolRegistry? = nil,
            proposalCloud: (any MemoryCloudDatabase)? = nil,
            clock: @escaping @Sendable () -> Date = Date.init,
            timeZone: TimeZone = .current,
            localModel: (any LocalModelRuntime)? = nil,
            urlFetcher: URLFetcher? = nil
        ) {
            self.source = source
            self.notes = notes
            self.providers = providers
            self.router = router
            self.callTimeout = callTimeout
            self.retryDelay = retryDelay
            self.tools = tools
            self.connections = connections
            self.activity = activity
            self.monthlyBudgetUSD = monthlyBudgetUSD
            self.workingContext = workingContext
            self.writerCursor = writerCursor
            self.prepareForCompaction = prepareForCompaction
            self.writeRegistry = writeRegistry
            self.proposalCloud = proposalCloud
            self.clock = clock
            self.timeZone = timeZone
            self.localModel = localModel
            self.urlFetcher = urlFetcher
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

    /// Licence notices of the agent runtime's bundled code, which the app must show (an acknowledgements screen).
    public static var thirdPartyNotices: String { PiDurable.thirdPartyNotices }

    /// Source on this device.
    public nonisolated let source: SourceStore
    let configuration: Configuration
    var harness: Harness
    let reopenHarness: @Sendable () async throws -> Harness
    private let router: any BrainRouter
    private let toolCalls: ToolCalls
    private let activityRecorder: ActivityRecorder?
    private let usageTracker: TurnUsageTracker
    private let spendMonitor: SpendMonitor
    let writeCoordinator: TurnWriteCoordinator
    let proposalClaimManager: ProposalClaimManager?
    private let lockedPath: String?
    private let connectionStatus: Mutex<ConnectionStatus>
    private var subscribers: [UUID: AsyncStream<TurnEvent>.Continuation] = [:]
    private var forwarder: Task<Void, Never>?
    /// Entries this runner appended and already announced, so the Source forwarder skips them.
    private var announced: Set<SourceEntryID> = []
    private var turn: Turn?
    private struct PendingPrivateTurn: Codable {
        let message: SourceEntryID
        let previousReply: SourceEntryID?
    }

    private static let pendingPrivateTurnKey = "engine.pendingPrivateTurn"
    /// The reply of the Turn in flight, if any.
    public private(set) var inFlight: InFlightReply?

    /// Accumulates per-Turn token usage and estimated cost across one or more Gemini calls in a Turn.
    private final class TurnUsageTracker: Sendable {
        struct Totals: Sendable {
            var inputTokens: Int = 0
            var outputTokens: Int = 0
            var cachedTokens: Int = 0
            var estimatedCostUSD: Double = 0
            var callCount: Int = 0
            var lastBrain: Brain?
            var lastInputTokens: Int = 0
            var lastCachedTokens: Int = 0
        }

        private let state = Mutex<[ConversationID: Totals]>([:])

        func reset(_ conversation: ConversationID) {
            state.withLock { $0[conversation] = Totals() }
        }

        func record(
            in conversation: ConversationID,
            brain: Brain,
            input: Int,
            output: Int,
            cached: Int
        ) {
            let cost = GeminiPricing.estimateCostUSD(
                brain: brain, inputTokens: input, outputTokens: output, cachedTokens: cached)
            state.withLock { map in
                var totals = map[conversation] ?? Totals()
                totals.inputTokens += max(0, input)
                totals.outputTokens += max(0, output)
                totals.cachedTokens += max(0, cached)
                totals.estimatedCostUSD += cost
                totals.callCount += 1
                totals.lastBrain = brain
                totals.lastInputTokens = max(0, input)
                totals.lastCachedTokens = max(0, cached)
                map[conversation] = totals
            }
        }

        func take(_ conversation: ConversationID) -> Totals? {
            state.withLock { $0.removeValue(forKey: conversation) }
        }
    }

    private final class Turn: Sendable {
        let message: SourceEntry
        let choice: BrainChoice
        let corePlacement: CorePlacement
        let startedAt: ContinuousClock.Instant
        let stopRequested = Mutex(false)
        let hadOutput = Mutex(false)
        let hadToolCall = Mutex(false)
        let conversation = Mutex<Conversation?>(nil)
        /// The Private model's load the Turn is waiting for, so Stop can stop waiting.
        let localModelLoad = Mutex<Task<Void, any Error>?>(nil)
        init(
            message: SourceEntry, choice: BrainChoice, corePlacement: CorePlacement,
            startedAt: ContinuousClock.Instant = .now
        ) {
            self.message = message
            self.choice = choice
            self.corePlacement = corePlacement
            self.startedAt = startedAt
        }
    }

    // MARK: Opening and closing

    /// Opens the runner: opens the kit's working state beside Source, registers the providers, and ends as
    /// interrupted any Turn of this device that the app quit in the middle of.
    public static func open(_ configuration: Configuration) async throws -> TurnRunner {
        let lockedPath = try WorkingStateLock.acquire(configuration.source.url)
        do {
            let models = Models(
                credentials: InMemoryCredentialStore(), builtinProviders: false, catalog: nil, runtime: .shared)
            switch configuration.providers {
            case .gemini(let apiKey, let baseURL):
                try await models.register(GeminiProvider.provider(apiKey: apiKey, baseURL: baseURL))
            case .scripted(let providers):
                for provider in providers { try await provider.install(into: models) }
            }
            if let localModel = configuration.localModel {
                try await models.register(LocalModelProvider.provider(runtime: localModel))
            }
            let storage: PiDurableKit.Storage =
                if let url = configuration.source.url {
                    .sqlite(at: url, tablePrefix: SourceStore.kitTablePrefix)
                } else {
                    .memory
                }
            let toolCalls = ToolCalls()
            let spendMonitor = SpendMonitor(
                source: configuration.source,
                activity: configuration.activity,
                budgetProvider: configuration.monthlyBudgetUSD,
                clock: configuration.clock
            )
            let activityRecorder = configuration.activity.map {
                ActivityRecorder(store: $0, spendMonitor: spendMonitor, clock: configuration.clock)
            }
            let usageTracker = TurnUsageTracker()
            let scriptedProviders: [ScriptedProvider] =
                if case .scripted(let providers) = configuration.providers { providers } else { [] }
            let memorySource = configuration.source
            let memoryNotes = configuration.notes
            let workingContextPolicy = configuration.workingContext
            let writerCursor = configuration.writerCursor
            let prepareForCompaction = configuration.prepareForCompaction
            let readerTools = ReaderTools.make(source: memorySource, notes: memoryNotes)
                .map { $0.kitTool(calls: toolCalls, source: memorySource, activity: activityRecorder) }
            var extensions: [Extension] = [
                Extension(
                    "zwei-memory",
                    tools: readerTools,
                    sections: [
                        PromptSection("reader-guidance", tag: false, text: ReaderTools.guidance),
                        PromptSection("core-update-guidance", tag: false, text: """
                            When the user explicitly asks you to remember or correct durable information about
                            themselves, call update_core_memory if available. Only confirm a Core update when the
                            tool reports a successful save. If the tool is unavailable or the save is unconfirmed,
                            explain that you could not confirm the update.
                            """),
                        // Placement A puts Core in the system text (loses cache after each Writer run).
                        // Placement B (default) omits Core here so the system text stays fixed and Core arrives in the
                        // appended `.memoryUpdated` Source entry (§3.8).
                        PromptSection("core-memory", tag: true) { _ in
                            guard workingContextPolicy.corePlacement() == .systemText,
                                let core = try? memoryNotes.core(),
                                !core.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            else { return nil }
                            return "## Core\n\(core.body)"
                        },
                    ]),
                Extension("zwei-working-context") {
                    Hook.beforeRequest { _, context in
                        activityRecorder?.markRequestStart(in: context.conversationId)
                        return nil
                    }
                    Hook.afterResponse { message, context in
                        let override = scriptedProviders.first(where: { $0.id == message.provider.rawValue })?
                            .takeDeliveredUsage()
                        let brain = Brain(modelID: message.model) ?? .hydrogen
                        let input = override?.input ?? message.usage.input
                        let output = override?.output ?? message.usage.output
                        let cached = override?.cached ?? message.usage.cacheRead
                        usageTracker.record(
                            in: context.conversationId, brain: brain, input: input, output: output, cached: cached)
                        activityRecorder?.recordModelResponse(
                            message, usageOverride: override, in: context.conversationId)
                    }
                    Hook.beforeCompact { request, _ in
                        // Cold Turns prepare before choosing their cut. The kit can also start threshold or
                        // overflow compactions itself, including during a Turn: those must run the Writer too.
                        if request.reason != .manual { await prepareForCompaction?() }
                        return await CompactionSummarizer.beforeCompact(
                            request: request,
                            source: memorySource,
                            notes: memoryNotes,
                            writerCursor: writerCursor
                        )
                    }
                },
            ]
            var allConfiguredTools = configuration.tools
            if let writeRegistry = configuration.writeRegistry {
                let existingNames = Set(allConfiguredTools.map(\.name))
                let writeTools = writeRegistry.tools(now: configuration.clock).filter { !existingNames.contains($0.name) }
                allConfiguredTools.append(contentsOf: writeTools)
            }
            let writeCoordinator = TurnWriteCoordinator(tools: allConfiguredTools, registry: configuration.writeRegistry)
            if !allConfiguredTools.isEmpty {
                var allTools = allConfiguredTools
                if !allTools.contains(where: { $0.name == ReadItemTool.name }) {
                    allTools.append(ReadItemTool.make(source: configuration.source))
                }
                let kitTools = allTools.map {
                    $0.kitTool(
                        calls: toolCalls, source: configuration.source, activity: activityRecorder,
                        writes: writeCoordinator)
                }
                var sections: [PromptSection] = [
                    PromptSection("items-guidance", tag: false, text: ReadItemTool.guidance)
                ]
                if allConfiguredTools.contains(where: { $0.isWrite }) {
                    sections.append(PromptSection("writes-guidance", tag: false, text: WriteToolRegistry.guidance))
                }
                if allConfiguredTools.contains(where: { $0.name.hasPrefix("gmail_") }) {
                    sections.append(PromptSection("gmail-citations", tag: false, text: GmailTools.citationGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name.contains("_x_") || $0.name.hasPrefix("x_") }) {
                    sections.append(PromptSection("x-citations", tag: false, text: XTools.citationGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name.hasPrefix("github_") }) {
                    sections.append(PromptSection("github-citations", tag: false, text: GitHubTools.citationGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name.hasPrefix("calendar_") }) {
                    sections.append(PromptSection("calendar-citations", tag: false, text: CalendarTools.citationGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name.hasPrefix("reminders_") }) {
                    sections.append(PromptSection("reminders-citations", tag: false, text: RemindersTools.citationGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name == "reminders_create" }) {
                    sections.append(
                        PromptSection(
                            "reminders-suggestions", tag: false, text: WriteToolRegistry.reminderSuggestionGuidance))
                }
                if allConfiguredTools.contains(where: { $0.name == GeminiSearch.toolName }) {
                    sections.append(PromptSection("google-search-guidance", tag: false, text: GeminiSearch.guidance))
                }
                if allConfiguredTools.contains(where: { $0.name == WebPageReader.toolName }) {
                    sections.append(PromptSection("web-page-guidance", tag: false, text: WebPageReader.guidance))
                }
                let writeHooks: [Hook] = [
                    Hook.beforeTool { call, context in
                        await writeCoordinator.beforeTool(call, context: context)
                    }
                ]
                extensions.append(Extension("zwei-tools", tools: kitTools, sections: sections, hooks: writeHooks))
            }
            // Unfinished kit runs are not resumed: a Turn cut off by an app exit ends as interrupted, and Retry
            // starts it afresh.
            let installedExtensions = extensions
            let reopenHarness: @Sendable () async throws -> Harness = {
                try await Harness.open(
                    storage, models: models, extensions: installedExtensions,
                    settings: Self.kitSettings(for: configuration.workingContext), resume: false)
            }
            let harness = try await reopenHarness()
            let runner = TurnRunner(
                configuration: configuration, harness: harness, reopenHarness: reopenHarness, toolCalls: toolCalls,
                activityRecorder: activityRecorder, usageTracker: usageTracker, spendMonitor: spendMonitor,
                writeCoordinator: writeCoordinator, lockedPath: lockedPath)
            try await runner.start()
            return runner
        } catch {
            WorkingStateLock.release(lockedPath)
            throw error
        }
    }

    private init(
        configuration: Configuration, harness: Harness, reopenHarness: @escaping @Sendable () async throws -> Harness,
        toolCalls: ToolCalls,
        activityRecorder: ActivityRecorder?, usageTracker: TurnUsageTracker, spendMonitor: SpendMonitor,
        writeCoordinator: TurnWriteCoordinator, lockedPath: String?
    ) {
        self.configuration = configuration
        source = configuration.source
        self.harness = harness
        self.reopenHarness = reopenHarness
        if let configuredRouter = configuration.router {
            self.router = configuredRouter
        } else {
            switch configuration.providers {
            case .gemini(let apiKey, let baseURL):
                self.router = Decision1Router(apiKey: apiKey, baseURL: baseURL)
            case .scripted:
                self.router = FixedBrainRouter(.hydrogen)
            }
        }
        self.toolCalls = toolCalls
        self.activityRecorder = activityRecorder
        self.usageTracker = usageTracker
        self.spendMonitor = spendMonitor
        self.writeCoordinator = writeCoordinator
        self.proposalClaimManager = configuration.proposalCloud.map(ProposalClaimManager.init(cloud:))
        self.lockedPath = lockedPath
        connectionStatus = Mutex(configuration.connections)
        toolCalls.setOnToolCalled { [weak self] turn, name in
            await self?.handleToolCalled(turn: turn, name: name)
        }
    }

    private func handleToolCalled(turn turnID: SourceEntryID, name: String) {
        if turn?.message.id == turnID {
            turn?.hadToolCall.withLock { $0 = true }
        }
        emit(.toolCalled(turn: turnID, name: name))
    }

    private func start() throws {
        let changes = source.changes()
        forwarder = Task { [weak self] in
            for await entry in changes { await self?.forward(entry) }
        }
        let marker = try source.localValue(for: Self.pendingPrivateTurnKey)
        if let marker, let pending = try? JSONDecoder().decode(PendingPrivateTurn.self, from: marker) {
            if let message = try source.entry(pending.message),
                message.kind == .message, message.device == source.device, !message.isForgotten,
                try lastLocalReply(to: pending.message)?.id == pending.previousReply
            {
                try append(NewEntry(
                    kind: .reply, target: pending.message, text: "", status: .failed(.interrupted),
                    author: Brain.private.model, turn: TurnMetadata(origin: .private)))
            }
            try source.setLocalValue(nil, for: Self.pendingPrivateTurnKey)
        }
        // Legacy messages can have no saved origin.
        if let message = try source.newest(.message, by: source.device),
            try source.entries(targeting: message.id).allSatisfy({ $0.kind != .reply })
        {
            try append(
                NewEntry(
                    kind: .reply, target: message.id, text: "", status: .failed(.interrupted)))
        }
    }

    /// Updates the connection status of optional read-only tools (Gmail, X) and emits a setup status change if needed.
    public func updateConnections(_ status: ConnectionStatus) {
        let previous = missingSetup
        connectionStatus.withLock { $0 = status }
        if missingSetup != previous { emit(.setupStatusChanged(missingSetup)) }
    }

    // The runner owns retrying, so the kit must surface a failed call at once. Partial replies commit (and so stream
    // to views) every 50 ms. Each Brain has its own working-context budget (`maxTokens` and `keepRecentTokens`).
    static func kitSettings(
        for policy: WorkingContextPolicy,
        brain: Brain = .hydrogen,
        keepRecentOverride: Int? = nil
    ) -> Settings {
        let budget = policy.budget(for: brain)
        let reserveTokens = max(16_384, GeminiProvider.contextWindow - budget.maxTokens)
        return Settings(
            stream: Settings.Stream(maxRetries: 0),
            retry: Settings.Retry(enabled: false),
            compaction: Settings.Compaction(
                enabled: true,
                reserveTokens: reserveTokens,
                keepRecentTokens: keepRecentOverride ?? budget.keepRecentTokens,
                backgroundTokens: 0
            ),
            progress: Settings.Progress(partialInterval: .milliseconds(50))
        )
    }

    /// The thinking level configured on the current working conversation, for engine tests.
    func currentWorkingThinkingLevel() async -> String? {
        guard let state = loadWorkingState(),
            let conversation = try? await harness.conversation(ConversationID(state.conversation)),
            let agent = try? await conversation.agent()
        else { return nil }
        return agent.thinkingLevel.rawValue
    }

    /// Stops the Turn in flight, closes the kit's working state and ends every event stream. Source stays open: it
    /// belongs to whoever opened it.
    public func close() async throws {
        try await stop()
        forwarder?.cancel()
        defer { WorkingStateLock.release(lockedPath) }
        try await closeHarness()
        for continuation in subscribers.values { continuation.finish() }
        subscribers = [:]
    }

    func closeHarness() async throws {
        do {
            try await harness.close()
        } catch PiDurableError.sessionFailed {
            _ = try await harness.closed()
        }
    }

    // MARK: Events

    /// A stream of every change from now on. It starts with the setup status and, if a Turn is running, its reply.
    public func events() -> AsyncStream<TurnEvent> {
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(.setupStatusChanged(missingSetup))
        if let inFlight { continuation.yield(.replyStarted(inFlight)) }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    func emit(_ event: TurnEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func forward(_ entry: SourceEntry) {
        if announced.remove(entry.id) != nil { return }
        emit(.entryAdded(entry))
    }

    /// Appends to Source and announces the entry at once, so it reaches views in order with the reply's events.
    @discardableResult
    func append(_ draft: NewEntry) throws -> SourceEntry {
        let entry = try source.append(draft)
        announced.insert(entry.id)
        emit(.entryAdded(entry))
        return entry
    }

    /// What is not connected. Empty when everything is.
    public nonisolated var missingSetup: [SetupGap] {
        let connections = connectionStatus.withLock { $0 }
        var gaps: [SetupGap] = []
        if !connections.gmailConnected { gaps.append(.gmailNotConnected) }
        if !connections.xConnected { gaps.append(.xNotConnected) }
        return gaps
    }

    // MARK: Intents

    /// Writes your message to Source and starts its Turn. Returns the message once the Turn has started; the reply
    /// streams on ``events()``.
    ///
    /// - Parameters:
    ///   - text: The message text.
    ///   - force: A Gemini Brain to Force for this message only, skipping Routing and disabling Step-up. Private is not
    ///     a Force: it is the device's toggle (``sendPrivately(_:)``), so `.private` here routes as unforced.
    /// - Throws: ``TurnError/replyInProgress`` while this device's previous Turn is still running.
    @discardableResult
    public func send(_ text: String, force: Brain? = nil) async throws -> SourceEntry {
        try await send(text, choice: BrainChoice(force: force))
    }

    /// Sends while this device's Private toggle is on: the Turn runs on ``Configuration/localModel``, without Routing
    /// or Step-up, and its reply's origin is `private`. Otherwise as ``send(_:force:)``.
    @discardableResult
    public func sendPrivately(_ text: String) async throws -> SourceEntry {
        try await send(text, choice: .private)
    }

    private func send(_ text: String, choice: BrainChoice) async throws -> SourceEntry {
        guard turn == nil else { throw TurnError.replyInProgress }
        let message = try append(.message(text))
        // A reply that plainly accepts the latest open Proposal confirms it; if it cannot, the Brain answers it.
        if configuration.writeRegistry != nil, ProposalReplyClassifier.isPlainAcceptance(text),
            let openProposal = latestOpenProposal(), (try? await confirmProposal(openProposal.id)) != nil
        {
            return message
        }
        try await startTurn(for: message, choice: choice, previousReply: nil)
        return message
    }

    /// Stops the Turn in flight. The text so far is kept, and the reply ends as ``ReplyStatus/stopped``. Does nothing
    /// when no Turn is running.
    public func stop() async throws {
        guard let turn else { return }
        turn.stopRequested.withLock { $0 = true }
        turn.localModelLoad.withLock { $0 }?.cancel()
        if let conversation = turn.conversation.withLock({ $0 }) {
            // The kit's abort returns once the provider call ends, which a hung provider may never do; the watchdog
            // bounds the wait below instead.
            Task { try? await conversation.abort() }
        }
        // Wait for the Turn to end, so a send straight after a stop is accepted.
        while self.turn === turn { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Answers this device's last message again, after its reply was stopped or failed.
    ///
    /// - Parameter force: Optional Gemini Brain to Force for this retry.
    /// - Throws: ``TurnError/nothingToRetry`` unless that message's latest reply is stopped or failed.
    public func retry(force: Brain? = nil, replyID: ZweiDomain.EntryID? = nil) async throws {
        try await retry(choice: BrainChoice(force: force), replyID: replyID)
    }

    /// Retries while this device's Private toggle is on: the last message is answered again on the Private Brain.
    ///
    /// - Throws: ``TurnError/nothingToRetry`` unless that message's latest reply is stopped or failed.
    public func retryPrivately(replyID: ZweiDomain.EntryID? = nil) async throws {
        try await retry(choice: .private, replyID: replyID)
    }

    private func lastLocalReply(to message: SourceEntryID) throws -> SourceEntry? {
        try source.entries(targeting: message).last { $0.kind == .reply && $0.device == source.device }
    }

    private func retry(choice: BrainChoice, replyID: SourceEntryID?) async throws {
        guard turn == nil else { throw TurnError.replyInProgress }
        guard let message = try source.newest(.message, by: source.device),
            !message.isForgotten, let reply = try lastLocalReply(to: message.id), !reply.isForgotten,
            replyID == nil || reply.id == replyID,
            reply.status?.isRetryable == true
        else { throw TurnError.nothingToRetry }
        try await startTurn(for: message, choice: choice, previousReply: reply.id)
    }

    /// "Send with Gemini" on a failed Private reply: answers this device's last message again as an ordinary routed
    /// Turn, with Step-up. A Private Turn never falls back to Gemini on its own; this is the only way it gets there.
    /// It changes nothing else: the device's Private toggle (kept by the app) stays as it was.
    ///
    /// - Throws: ``TurnError/nothingToRetry`` unless that message's latest reply is stopped or failed.
    public func sendWithGemini(replyID: ZweiDomain.EntryID? = nil) async throws {
        try await retry(replyID: replyID)
    }

    // MARK: Turns

    /// How a Turn's Brain is chosen: by Routing, by your Force, or by this device's Private toggle.
    private enum BrainChoice: Sendable {
        case routed
        case forced(Brain)
        case `private`

        /// Force takes a Gemini Brain; anything else routes as unforced.
        init(force: Brain?) {
            if let force, force.isGemini { self = .forced(force) } else { self = .routed }
        }
    }

    private func startTurn(for message: SourceEntry, choice: BrainChoice, previousReply: SourceEntryID?) async throws {
        if case .private = choice {
            let pending = PendingPrivateTurn(message: message.id, previousReply: previousReply)
            try source.setLocalValue(JSONEncoder().encode(pending), for: Self.pendingPrivateTurnKey)
        }
        let retrying = previousReply != nil
        let turn = Turn(
            message: message,
            choice: choice,
            corePlacement: configuration.workingContext.corePlacement())
        self.turn = turn
        let initialBrain: Brain
        switch choice {
        case .forced(let brain):
            initialBrain = brain
        case .private:
            initialBrain = .private
        case .routed:
            let recent = (try? source.page(before: message.id, limit: Decision1Router.defaultRecentEntriesLimit)) ?? []
            let routeStart = ContinuousClock.now
            do {
                let routed = try await router.route(message: message.text, recentEntries: recent)
                initialBrain = routed.isGemini ? routed : Decision1Router.fallbackBrain
                activityRecorder?.recordRoutingCall(
                    turn: message.id,
                    latencyMs: ActivityRecorder.elapsedMs(since: routeStart),
                    outcome: .succeeded
                )
            } catch {
                activityRecorder?.recordRoutingCall(
                    turn: message.id,
                    latencyMs: ActivityRecorder.elapsedMs(since: routeStart),
                    outcome: .failed(reason: ActivityRecorder.sanitizedFailureReason(String(describing: error)))
                )
                initialBrain = Decision1Router.fallbackBrain
            }
        }
        let reply = InFlightReply(message: message.id, author: initialBrain.model, text: "")
        inFlight = reply
        emit(.replyStarted(reply))
        // The first call is submitted before this returns; streaming, retries and Step-up run in the background. A
        // Private Turn first waits for the model to load, in the background too.
        let firstCall = initialBrain == .private ? nil : await call(initialBrain.model, for: turn, retrying: retrying)
        Task { await self.finish(turn, initialBrain: initialBrain, firstCall: firstCall, retrying: retrying) }
    }

    /// Waits for this device's Private model to load before a Private call is submitted, so a cold load (tens of
    /// seconds for a large model) isn't counted as the call going quiet (``CallTimeout``). Stop ends the wait at once;
    /// the load carries on. Returns why when the model won't load (nothing when stopped).
    private func loadLocalModel(for turn: Turn) async -> String? {
        guard let localModel = configuration.localModel else { return nil }
        let loading = Task { try await localModel.load() }
        turn.localModelLoad.withLock { $0 = loading }
        defer { turn.localModelLoad.withLock { $0 = nil } }
        if turn.stopRequested.withLock({ $0 }) { loading.cancel() }
        do {
            try await loading.value
            return nil
        } catch {
            return turn.stopRequested.withLock({ $0 }) ? nil : String(describing: error)
        }
    }

    /// One model call for a Turn: submitted, or failed before anything was sent.
    private enum Call {
        case submitted(Submission, AgentEventStream, fedThrough: SourceEntryID?)
        case settled(Outcome)
    }

    private func call(_ model: ModelID, for turn: Turn, retrying: Bool) async -> Call {
        do {
            let (conversation, fed) = try await prepareWorkingConversation(
                for: turn.message, model: model, retrying: retrying)
            if turn.stopRequested.withLock({ $0 }) { return .settled(.failed("Stopped")) }
            turn.conversation.withLock { $0 = conversation }
            toolCalls.expect(conversation.id, turn: turn.message.id)
            writeCoordinator.beginTurn(
                conversation: conversation.id, turnID: turn.message.id, userMessage: turn.message.text)
            activityRecorder?.expect(conversation.id, source: .chat, reference: .turn(turn.message.id))
            usageTracker.reset(conversation.id)
            let events = try await harness.watchEvents(conversation.id)
            let inputEntry = InputEntry(
                kind: "zwei.user",
                data: .object([
                    CompactionSummarizer.sourceIDKey: .string(turn.message.id.description),
                    CompactionSummarizer.writtenAtKey: .number(turn.message.writtenAt.timeIntervalSince1970),
                    CompactionSummarizer.kindKey: .string(turn.message.kind.rawValue),
                ]))
            // The current time goes with the message, not in the system text, so the cached prefix stays fixed.
            let note = Self.currentTimeNote(configuration.clock(), timeZone: configuration.timeZone)
            var submittedText = "\(note)\n\n\(turn.message.text)"
            if case .private = turn.choice {
                // Private Turns stay on-device and do not prefetch external URLs automatically.
            } else if let urlFetcher = configuration.urlFetcher {
                let pages = await Self.prefetchURLs(in: turn.message.text, using: urlFetcher)
                let formatted = WebPageReader.formatPrefetchedPages(pages)
                if !formatted.isEmpty {
                    submittedText += "\n\n\(formatted)"
                    for page in pages {
                        toolCalls.recordResult(
                            ToolResultRecord(toolName: WebPageReader.toolName, text: WebPageReader.formatToolOutput(page)),
                            citations: [], in: conversation.id)
                    }
                }
            }
            if turn.stopRequested.withLock({ $0 }) { return .settled(.failed("Stopped")) }
            let submission = try await conversation.submit(submittedText, whenBusy: .reject, entry: inputEntry)
            return .submitted(submission, events, fedThrough: fed)
        } catch {
            return .settled(.failed(String(describing: error)))
        }
    }

    /// Best-effort prefetch of up to ``WebPageReader/maxPrefetchURLs`` URLs mentioned in a user's prompt.
    private static func prefetchURLs(in text: String, using fetcher: @escaping URLFetcher) async -> [WebPage] {
        let urls = Array(WebPageReader.extractURLs(from: text).prefix(WebPageReader.maxPrefetchURLs))
        guard !urls.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, WebPage?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    let page = try? await fetcher(url)
                    return (index, page)
                }
            }
            var indexed: [(Int, WebPage)] = []
            for await (index, page) in group {
                if let page, !page.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    indexed.append((index, page))
                }
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// The current date, weekday, local time and time zone, as the line before each Turn's message and in each Run's
    /// prompt, so the model can resolve "Friday" or "tomorrow at 9": for example
    /// "[Now: Thursday 3 December 2026, 14:05, Europe/Berlin (UTC+01:00)]".
    static func currentTimeNote(_ now: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        let seconds = timeZone.secondsFromGMT(for: now)
        let offset = "UTC" + (seconds < 0 ? "-" : "+")
            + String(format: "%02d:%02d", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
        return "[Now: \(formatter.string(from: now)), \(timeZone.identifier) (\(offset))]"
    }

    /// Drives the Turn through its retry and Step-up policy, then writes the settled reply to Source.
    private func finish(_ turn: Turn, initialBrain: Brain, firstCall: Call?, retrying: Bool) async {
        // Only a routed Turn steps up: a forced or Private one stays on its Brain.
        let chain: [Brain] = if case .routed = turn.choice { initialBrain.stepUpChain } else { [initialBrain] }
        var lastBrain = initialBrain
        var lastOutcome: Outcome = .failed("The reply ended without an answer")
        var lastFed: SourceEntryID?
        var outputs: [ToolResultRecord] = []
        var citations: [EmailCitation] = []
        // Why this device's Private model wouldn't load. The Turn ends at once: loading again now would fail alike.
        var localModelFailure: String?

        brainLoop: for (brainIndex, brain) in chain.enumerated() {
            lastBrain = brain
            if brainIndex > 0 {
                let steppedReply = InFlightReply(message: turn.message.id, author: brain.model, text: "")
                inFlight = steppedReply
                emit(.replyStarted(steppedReply))
            }

            for attempt in 0...1 {
                if turn.stopRequested.withLock({ $0 }) { break brainLoop }

                let first = brainIndex == 0 && attempt == 0
                let currentCall: Call
                if first, let firstCall {
                    currentCall = firstCall
                } else {
                    if let current = inFlight, !current.text.isEmpty {
                        inFlight?.text = ""
                        emit(.replyRewritten(message: turn.message.id, ""))
                    }
                    if brain == .private, let failure = await loadLocalModel(for: turn) {
                        localModelFailure = failure
                        break brainLoop
                    } else if turn.stopRequested.withLock({ $0 }) {
                        break brainLoop
                    } else {
                        currentCall = await call(brain.model, for: turn, retrying: first ? retrying : true)
                    }
                }

                let outcome: Outcome
                var fed: SourceEntryID?
                switch currentCall {
                case .settled(let settled):
                    outcome = settled
                case .submitted(let submission, let events, let fedThrough):
                    fed = fedThrough
                    let message = turn.message.id
                    outcome = await Self.drive(
                        submission, events: events, harness: harness, timeout: configuration.callTimeout
                    ) { text in await self.showProgress(text, of: message) }
                }
                if let conversation = turn.conversation.withLock({ $0 }) {
                    let captured = toolCalls.takeResults(conversation.id)
                    outputs.append(contentsOf: captured.results)
                    citations = captured.citations
                }
                lastOutcome = outcome
                lastFed = fed

                if turn.stopRequested.withLock({ $0 }) { break brainLoop }

                switch outcome {
                case .answered:
                    break brainLoop
                case .timedOut:
                    if let conversation = turn.conversation.withLock({ $0 }) {
                        Task { try? await conversation.abort() }
                    }
                    let afterWork = turn.hadOutput.withLock({ $0 }) || turn.hadToolCall.withLock({ $0 })
                    if attempt == 0 { continue }
                    if afterWork { break brainLoop }
                    continue brainLoop
                case .failed(let detail):
                    let kind = GeminiErrorClassifier.classify(detail)
                    guard kind.isRetryable else { break brainLoop }
                    let afterWork = turn.hadOutput.withLock({ $0 }) || turn.hadToolCall.withLock({ $0 })
                    let willRetry = attempt == 0
                    let willStepUp = attempt == 1 && !afterWork && kind.allowsStepUp && brainIndex + 1 < chain.count
                    guard willRetry || willStepUp else { break brainLoop }
                    if kind == .rateLimited, configuration.retryDelay > .zero {
                        try? await Task.sleep(for: configuration.retryDelay)
                        if turn.stopRequested.withLock({ $0 }) { break brainLoop }
                    }
                    if willRetry { continue }
                    continue brainLoop
                }
            }
        }

        let origin: TurnMetadata.Origin =
            switch turn.choice {
            case .private: .private
            case .forced: .forced
            case .routed: lastBrain != initialBrain ? .steppedUp(from: initialBrain) : .routed
            }
        await end(
            turn, brain: lastBrain, origin: origin, outcome: lastOutcome, fedBefore: lastFed,
            outputs: outputs, citations: citations, localModelFailure: localModelFailure)
    }

    /// Shows the reply's text so far: a delta when it only grew, else the whole text.
    private func showProgress(_ text: String, of message: SourceEntryID) {
        if !text.isEmpty, turn?.message.id == message {
            turn?.hadOutput.withLock { $0 = true }
        }
        guard var reply = inFlight, reply.message == message, reply.text != text else { return }
        let previous = reply.text
        reply.text = text
        inFlight = reply
        if text.hasPrefix(previous) {
            emit(.replyDelta(message: message, String(text.dropFirst(previous.count))))
        } else {
            emit(.replyRewritten(message: message, text))
        }
    }

    /// Ends the Turn: writes its reply to Source and records how far the kit conversation now holds Source.
    private func end(
        _ turn: Turn, brain: Brain, origin: TurnMetadata.Origin, outcome: Outcome, fedBefore: SourceEntryID?,
        outputs: [ToolResultRecord], citations: [EmailCitation], localModelFailure: String? = nil
    ) async {
        let stopped = turn.stopRequested.withLock { $0 }
        let conversation = turn.conversation.withLock { $0 }
        if case .timedOut = outcome, let conversation {
            // End now; the abandoned call is aborted in the background, and the next Turn forks a fresh working
            // conversation if this one is still busy.
            Task { try? await conversation.abort() }
        }
        let elapsed = ContinuousClock.now - turn.startedAt
        let elapsedMs = max(
            0, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
        var metadata = TurnMetadata(origin: origin, durationMs: elapsedMs, corePlacement: turn.corePlacement)
        var draft = NewEntry(
            kind: .reply, target: turn.message.id, text: inFlight?.text ?? "", author: brain.model,
            toolResults: outputs, turn: metadata)
        var aiStudioStop: (detail: String, kind: GeminiErrorKind)?
        var lastRequestSnapshot: WorkingContextSnapshot?
        let trackedUsage = conversation.flatMap { usageTracker.take($0.id) }
        switch outcome {
        case .answered(let text, let author, let usage):
            // Recovery is operational state even when Activity recording is disabled.
            spendMonitor.recordGeminiSuccess()
            draft.text = text
            draft.author = author ?? draft.author
            draft.status = .complete
            let effectiveBrain = draft.author?.brain ?? brain
            if let trackedUsage, trackedUsage.callCount > 0 {
                metadata.inputTokens = trackedUsage.inputTokens > 0 ? trackedUsage.inputTokens : nil
                metadata.outputTokens = trackedUsage.outputTokens > 0 ? trackedUsage.outputTokens : nil
                metadata.cachedTokens = trackedUsage.cachedTokens
                metadata.estimatedCostUSD = trackedUsage.estimatedCostUSD
                lastRequestSnapshot = WorkingContextSnapshot(
                    brain: trackedUsage.lastBrain ?? effectiveBrain,
                    requestAt: configuration.clock(),
                    inputTokens: trackedUsage.lastInputTokens,
                    cachedTokens: trackedUsage.lastCachedTokens)
            } else if let usage {
                metadata.inputTokens = usage.input > 0 ? usage.input : nil
                metadata.outputTokens = usage.output > 0 ? usage.output : nil
                metadata.cachedTokens = usage.cacheRead
                metadata.estimatedCostUSD = GeminiPricing.estimateCostUSD(
                    brain: effectiveBrain, inputTokens: usage.input, outputTokens: usage.output,
                    cachedTokens: usage.cacheRead)
                lastRequestSnapshot = WorkingContextSnapshot(
                    brain: effectiveBrain,
                    requestAt: configuration.clock(),
                    inputTokens: usage.input,
                    cachedTokens: usage.cacheRead)
            }
            if let turnCalls = try? configuration.activity?.calls(forTurn: turn.message.id), !turnCalls.isEmpty {
                let totalCost = turnCalls.reduce(0.0) { $0 + $1.estimatedCostUSD }
                metadata.estimatedCostUSD = totalCost
            }
            draft.turn = metadata
            draft.citations = citations
        case _ where stopped:
            draft.status = .stopped
        case _ where localModelFailure != nil:
            draft.text = ""
            draft.status = .failed(.localModelUnavailable(localModelFailure ?? ""))
        case .timedOut:
            draft.status = .failed(.timedOut)
        case .failed(let detail):
            draft.text = ""
            draft.status = .failed(.providerError(detail))
            let kind = GeminiErrorClassifier.classify(detail)
            if kind == .quotaExhausted || kind == .rateLimited {
                aiStudioStop = (detail, kind)
            }
        }
        do {
            let reply = try append(draft)
            if case .private = turn.choice {
                // A stale marker is harmless if the new reply has already committed.
                try? source.setLocalValue(nil, for: Self.pendingPrivateTurnKey)
            }
            if let conversation {
                recordFed(
                    conversation, before: fedBefore, turn: turn.message, reply: reply,
                    lastRequest: lastRequestSnapshot)
                let (stagedWrites, directResults) = writeCoordinator.takeTurnWriteArtifacts(in: conversation.id)
                if !directResults.isEmpty {
                    let summary = Self.summarizeWriteResults(directResults)
                    try append(
                        NewEntry(
                            kind: .writeResult,
                            target: turn.message.id,
                            text: summary,
                            writeResult: WriteResultPayload(proposalID: nil, results: directResults)
                        ))
                }
                if !stagedWrites.isEmpty {
                    let previousOpen = latestOpenProposal()
                    let summary = Self.summarizeProposal(stagedWrites)
                    try append(
                        NewEntry(
                            kind: .proposal,
                            target: turn.message.id,
                            text: summary,
                            proposal: ProposalPayload(
                                writes: stagedWrites,
                                supersedes: previousOpen?.id,
                                turnID: turn.message.id
                            )
                        ))
                }
            }
        } catch {
            // Source could not be written (closed under us); the Turn is lost on this device.
        }
        if let aiStudioStop {
            spendMonitor.recordAIStudioStop(detail: aiStudioStop.detail, kind: aiStudioStop.kind)
        }
        inFlight = nil
        if self.turn === turn { self.turn = nil }
        emit(.replyEnded(message: turn.message.id))
    }

    // MARK: Driving one provider call

    enum Outcome: Sendable {
        case answered(text: String, author: ModelID?, usage: Usage?)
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
            // Progress and the settled submission, in commit order, so all progress lands before the Turn ends.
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
            // A storage failure can close both the event stream and the submission before either yields a result.
            group.addTask {
                guard case .failed = try? await harness.closed() else { return nil }
                return .failed("The chat session stopped after a storage error. Try sending again.")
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
                text: message.text, author: ModelID(provider: message.provider.rawValue, model: message.model),
                usage: message.usage)
        case .done(_, nil):
            return .failed("The model gave no answer")
        case .unanswered(_, let reason, let detail):
            return .failed(detail?.stringValue ?? reason)
        case .queued, .placed:
            return .failed("The reply did not settle")
        }
    }
}

/// Exactly one runner per Zwei file in this process (kit issue 5: two harnesses on one store both resume unfinished
/// runs, so tool calls run twice).
enum WorkingStateLock {
    private static let open = Mutex<Set<String>>([])

    static func acquire(_ url: URL?) throws -> String? {
        guard let url else { return nil }
        let path = url.standardizedFileURL.path
        try open.withLock { paths in
            guard paths.insert(path).inserted else { throw TurnError.workingStateInUse(url) }
        }
        return path
    }

    static func release(_ path: String?) {
        guard let path else { return }
        _ = open.withLock { $0.remove(path) }
    }
}
