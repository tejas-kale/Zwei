import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain
import ZweiMemory
import ZweiSource

/// The outcome of one ``MemoryWriter`` attempt.
public enum WriterRunOutcome: Sendable, Equatable {
    public enum SkipReason: Sendable, Equatable {
        case notTriggered
        case alreadyRunning
        case leaseHeldByOther
        case noNewEntries
    }

    /// The Writer processed new Source entries, updated notes/Core, rebuilt derived views, appended a silent
    /// `.memoryUpdated` entry and advanced the lease cursor.
    case completed(
        processedCount: Int,
        newCursor: ZweiDomain.EntryID,
        author: ModelID?,
        memoryUpdatedEntryID: ZweiDomain.EntryID,
        derived: MemoryDerivedViews
    )
    /// The run did not execute.
    case skipped(SkipReason)
    /// The run failed; the lease cursor did NOT advance.
    case failed(reason: String, consecutiveFailures: Int)
}

/// Runs Zwei's long-term memory Writer: always on Hydrogen, under a CloudKit lease, silent in the Chat.
///
/// Triggered after ~10 minutes of quiet or ~20 new Source entries (whichever comes first), before compaction, or from
/// the iPhone's `BGProcessingTask`. Reads Source since the lease cursor, Core and the Topic notes list; opens and
/// revises Topic notes and Core via tools; rebuilds Links, Timeline and Recent by code; and appends one silent
/// `.memoryUpdated` Source entry.
public actor MemoryWriter {
    public struct Configuration: Sendable {
        public var source: SourceStore
        public var notes: MemoryNoteStore
        public var cloud: any MemoryCloudDatabase
        public var providers: TurnRunner.Configuration.Providers
        public var triggerPolicy: WriterTriggerPolicy
        public var leaseDuration: TimeInterval
        public var renewalInterval: Duration
        public var callTimeout: CallTimeout
        public var includeCoreInUpdateEntry: Bool
        public var clock: @Sendable () -> Date
        public var redactedEntryIDs: @Sendable () -> Set<ZweiDomain.EntryID>
        /// Activity store for recording the Writer's Gemini Calls under the Writer Spend category.
        public var activity: ActivityStore?
        /// Monthly Budget in USD, checked at 80% after Writer Calls.
        public var monthlyBudgetUSD: (@Sendable () -> Double?)?
        /// Overrides `includeCoreInUpdateEntry` dynamically from the "Memory in prompt" setting.
        public var corePlacement: (@Sendable () -> CorePlacement)?

        public init(
            source: SourceStore,
            notes: MemoryNoteStore,
            cloud: any MemoryCloudDatabase,
            providers: TurnRunner.Configuration.Providers,
            triggerPolicy: WriterTriggerPolicy = WriterTriggerPolicy(),
            leaseDuration: TimeInterval = WriterLease.defaultDuration,
            renewalInterval: Duration = WriterLease.defaultRenewalInterval,
            callTimeout: CallTimeout = .standard,
            includeCoreInUpdateEntry: Bool = true,
            clock: @escaping @Sendable () -> Date = { Date() },
            redactedEntryIDs: @escaping @Sendable () -> Set<ZweiDomain.EntryID> = { [] },
            activity: ActivityStore? = nil,
            monthlyBudgetUSD: (@Sendable () -> Double?)? = nil,
            corePlacement: (@Sendable () -> CorePlacement)? = nil
        ) {
            self.source = source
            self.notes = notes
            self.cloud = cloud
            self.providers = providers
            self.triggerPolicy = triggerPolicy
            self.leaseDuration = leaseDuration
            self.renewalInterval = renewalInterval
            self.callTimeout = callTimeout
            self.includeCoreInUpdateEntry = includeCoreInUpdateEntry
            self.clock = clock
            self.redactedEntryIDs = redactedEntryIDs
            self.activity = activity
            self.monthlyBudgetUSD = monthlyBudgetUSD
            self.corePlacement = corePlacement
        }
    }

    private let configuration: Configuration
    private let leaseManager: WriterLeaseManager
    private var isRunning = false
    private var statusValue: WriterStatus
    private var monitorTask: Task<Void, Never>?
    private var quietCheckTask: Task<Void, Never>?

    public init(_ configuration: Configuration) {
        self.configuration = configuration
        self.leaseManager = WriterLeaseManager(cloud: configuration.cloud)
        self.statusValue = WriterStatus.load(from: configuration.source)
    }

    /// Current Writer status (last updated time, consecutive failures, and status line for Library).
    public var status: WriterStatus { statusValue }

    /// The last Source entry the Writer has processed (the lease cursor), or `nil` if none or unreadable. Compaction
    /// drops only what this has passed (§3.9).
    public func cursor() async -> ZweiDomain.EntryID? {
        try? await leaseManager.fetch()?.cursor
    }

    /// Starts observing Source changes and periodically checking the quiet-period threshold while the app is open.
    public func startMonitoring(quietPollInterval: Duration = .seconds(30)) {
        guard monitorTask == nil else { return }
        let changes = configuration.source.changes()
        monitorTask = Task { [weak self] in
            for await entry in changes {
                guard entry.kind != .memoryUpdated else { continue }
                _ = await self?.runIfTriggered()
            }
        }
        quietCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: quietPollInterval)
                if Task.isCancelled { break }
                _ = await self?.runIfTriggered()
            }
        }
    }

    /// Stops background monitoring tasks.
    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        quietCheckTask?.cancel()
        quietCheckTask = nil
    }

    /// Checks whether the trigger policy (10 minutes quiet or 20 new entries, whichever comes first) is met since the
    /// lease cursor, and runs the Writer if so.
    @discardableResult
    public func runIfTriggered() async -> WriterRunOutcome {
        guard !isRunning else { return .skipped(.alreadyRunning) }
        do {
            let lease = try await leaseManager.fetch()
            let unprocessed = try unprocessedEntries(after: lease?.cursor)
            guard let reason = configuration.triggerPolicy.evaluate(
                unprocessedEntries: unprocessed, now: configuration.clock()
            ) else {
                return .skipped(.notTriggered)
            }
            return await runNow(reason: reason)
        } catch {
            return recordFailure(reason: error.localizedDescription)
        }
    }

    public nonisolated func coreUpdateTool() -> ChatTool {
        var tool = ChatTool(
            name: "update_core_memory",
            description: "Save an explicit user request to remember or correct durable information about themselves in Core. Uses the user's current Chat message as the source."
        ) { _, context in
            switch await self.runExplicitUpdate(for: context.turn) {
            case .completed:
                return "Saved the update to Core."
            case .skipped:
                return "Core could not be updated right now. Tell the user the save was not confirmed."
            case .failed(let reason, _):
                return "Core update was not confirmed: \(reason)"
            }
        }
        tool.replaySafe = false
        return tool
    }

    private func runExplicitUpdate(for id: SourceEntryID) async -> WriterRunOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while isRunning && clock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return .skipped(.alreadyRunning)
            }
        }
        return await run(reason: .manual, coreRequest: id)
    }

    /// Runs the Writer immediately under the CloudKit lease (for example before compaction, from a `BGProcessingTask`,
    /// or after a trigger fires).
    @discardableResult
    public func runNow(reason: WriterTriggerReason = .manual) async -> WriterRunOutcome {
        await run(reason: reason, coreRequest: nil)
    }

    private func run(reason: WriterTriggerReason, coreRequest: SourceEntryID?) async -> WriterRunOutcome {
        guard !isRunning else { return .skipped(.alreadyRunning) }
        isRunning = true
        defer { isRunning = false }

        let lease: WriterLease
        do {
            guard let acquired = try await leaseManager.tryAcquire(
                holder: configuration.source.device,
                now: configuration.clock(),
                duration: configuration.leaseDuration
            ) else {
                return .skipped(.leaseHeldByOther)
            }
            lease = acquired
        } catch {
            return recordFailure(reason: error.localizedDescription)
        }

        // Keep the latest renewed lease in a mutex so the renewal task and completion path share the current changeTag.
        let activeLease = Mutex(lease)
        let renewalInterval = configuration.renewalInterval
        let leaseDuration = configuration.leaseDuration
        let clock = configuration.clock
        let leaseMgr = leaseManager
        let renewer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: renewalInterval)
                if Task.isCancelled { break }
                let snapshot = activeLease.withLock { $0 }
                if let renewed = try? await leaseMgr.renew(snapshot, now: clock(), duration: leaseDuration) {
                    activeLease.withLock { $0 = renewed }
                }
            }
        }
        defer { renewer.cancel() }

        do {
            let unprocessed = try unprocessedEntries(after: lease.cursor)
            let request = try coreRequest.flatMap { try configuration.source.entry($0) }
            if coreRequest != nil && (request?.kind != .message || request?.isForgotten != false) {
                try? await leaseManager.releaseWithoutAdvancingCursor(activeLease.withLock { $0 }, now: clock())
                return recordFailure(reason: "The requesting Chat message is unavailable.")
            }
            guard let lastEntryID = unprocessed.last?.id ?? request.map({ lease.cursor ?? $0.id }) else {
                try? await leaseManager.releaseWithoutAdvancingCursor(activeLease.withLock { $0 }, now: clock())
                return .skipped(.noNewEntries)
            }

            _ = try await configuration.notes.refresh()
            var prompt = try buildPrompt(unprocessed: unprocessed)
            if let request {
                prompt += """

                    ## Explicit Core update
                    The user requested an immediate Core correction in Source message [\(request.id)] below.
                    Apply the requested change with write_core, replacing any contradicted facts while preserving unrelated facts.
                    Cite [\(request.id)] on the updated lines. If the save is rejected, resolve the error before finishing.

                    \(request.text)
                    """
            }
            let (author, failureReason) = try await executeHydrogenRun(prompt: prompt, coreRequest: request?.id)
            if let failureReason {
                try? await leaseManager.releaseWithoutAdvancingCursor(activeLease.withLock { $0 }, now: clock())
                return recordFailure(reason: failureReason)
            }

            // Rebuild derived views (Recent, Links, Timeline) by code.
            let derived = try MemoryDerivedViews.rebuild(from: configuration.source, notes: configuration.notes)
            let core = try configuration.notes.core()
            if let request, !Self.coreCites(core, request.id) {
                try? await leaseManager.releaseWithoutAdvancingCursor(activeLease.withLock { $0 }, now: clock())
                return recordFailure(reason: "The Writer did not save a Core change citing the user's request.")
            }
            let allNotesSorted = try configuration.notes.topicNotes()
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
                .map { note in
                    RecentView.NoteSummary(
                        id: note.id, title: note.title, updatedAt: note.updatedAt, summary: note.summary)
                }

            let includeCore =
                if let placement = configuration.corePlacement {
                    placement() == .memoryUpdatedEntry
                } else {
                    configuration.includeCoreInUpdateEntry
                }
            let updateText = MemoryUpdateFormatter.format(
                recent: derived.recent,
                topicNotes: allNotesSorted,
                core: core,
                includeCore: includeCore
            )
            let updateEntry = try configuration.source.append(NewEntry(kind: .memoryUpdated, text: updateText))

            // Advance the cursor atomically and release the lease.
            renewer.cancel()
            _ = try await leaseManager.commitAndRelease(
                activeLease.withLock { $0 }, cursor: lastEntryID, now: clock())

            statusValue.recordSuccess(at: clock())
            statusValue.save(to: configuration.source)

            return .completed(
                processedCount: unprocessed.count,
                newCursor: lastEntryID,
                author: author,
                memoryUpdatedEntryID: updateEntry.id,
                derived: derived
            )
        } catch {
            renewer.cancel()
            try? await leaseManager.releaseWithoutAdvancingCursor(activeLease.withLock { $0 }, now: clock())
            return recordFailure(reason: error.localizedDescription)
        }
    }

    // MARK: Internals

    private func unprocessedEntries(after cursor: ZweiDomain.EntryID?) throws -> [SourceEntry] {
        let raw: [SourceEntry]
        if let cursor, try configuration.source.entry(cursor) != nil {
            raw = try configuration.source.entries(after: cursor)
        } else if cursor == nil {
            raw = try configuration.source.entries(after: nil)
        } else {
            // Cursor points at an entry not yet synced to this device; read all entries rather than dropping history.
            raw = try configuration.source.entries(after: nil)
        }
        return raw.filter { $0.kind != .memoryUpdated }
    }

    private func buildPrompt(unprocessed: [SourceEntry]) throws -> String {
        var sections: [String] = []

        if let core = try configuration.notes.core(),
            !core.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            sections.append("## Current Core (\(core.body.count)/\(TopicNote.coreCharacterLimit) characters)\n\(core.body)")
        } else {
            sections.append("## Current Core\n(empty)")
        }

        let topicNotes = try configuration.notes.topicNotes()
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        if topicNotes.isEmpty {
            sections.append("## Existing Topic notes\n(none yet)")
        } else {
            let list = topicNotes.map { note in
                let summary = note.summary.isEmpty ? "" : " — \(note.summary)"
                return "- \(note.title) (id: \(note.id))\(summary)"
            }.joined(separator: "\n")
            sections.append("## Existing Topic notes\n\(list)")
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let sourceLines = unprocessed.map { entry in
            "- [\(entry.id.description)] (\(formatter.string(from: entry.writtenAt)), \(entry.kind.rawValue)): \(Self.writerText(for: entry))"
        }.joined(separator: "\n")
        sections.append("## New Source entries since cursor (\(unprocessed.count))\n\(sourceLines)")

        sections.append(
            """
            Revise Topic notes and Core using the provided tools so every durable fact cites its Source entry UUID.
            Open any existing note with read_topic_note before revising it. Use the user's explicit corrections
            about themselves to replace contradictory Core facts and cite the user's message as evidence.
            """
        )
        return sections.joined(separator: "\n\n")
    }

    /// An entry as the Writer reads it. An Item also shows its details (a Reminder's due date, list and status, with
    /// when it was completed), so the Writer can note what is due or was finished, and when.
    private static func writerText(for entry: SourceEntry) -> String {
        guard let item = entry.item else { return entry.text }
        let details = item.details.filter { !$0.value.isEmpty }.map { "\($0.label): \($0.value)" }
        guard !details.isEmpty else { return entry.text }
        return "\(entry.text)\n  (\(item.service.rawValue) \(item.kind.rawValue): \(details.joined(separator: "; ")))"
    }

    /// Runs one throwaway Hydrogen conversation with ``WriterTools`` registered.
    private func executeHydrogenRun(prompt: String, coreRequest: SourceEntryID?) async throws
        -> (author: ModelID?, failureReason: String?)
    {
        let models = Models(
            credentials: InMemoryCredentialStore(), builtinProviders: false, catalog: nil, runtime: .shared)
        switch configuration.providers {
        case .gemini(let apiKey, let baseURL):
            try await models.register(GeminiProvider.provider(apiKey: apiKey, baseURL: baseURL))
        case .scripted(let providers):
            for provider in providers { try await provider.install(into: models) }
        }

        let toolCalls = ToolCalls()
        let writerTools = WriterTools.make(
            notes: configuration.notes,
            redactedEntryIDs: { [configuration] in
                configuration.redactedEntryIDs().union(configuration.source.redactedEntryIDs())
            },
            clock: configuration.clock,
            requiredCoreCitation: coreRequest
        ).map { $0.kitTool(calls: toolCalls, source: configuration.source) }

        let kitExtension = Extension(
            "zwei-memory-writer",
            tools: writerTools,
            sections: [PromptSection("writer-guidance", tag: false, text: WriterTools.guidance)]
        )

        var extensions: [Extension] = [kitExtension]
        let activityRecorder: ActivityRecorder?
        if let activityStore = configuration.activity {
            let spendMonitor = SpendMonitor(
                source: configuration.source,
                activity: activityStore,
                budgetProvider: configuration.monthlyBudgetUSD,
                clock: configuration.clock
            )
            let recorder = ActivityRecorder(
                store: activityStore,
                spendMonitor: spendMonitor,
                clock: configuration.clock
            )
            activityRecorder = recorder
            extensions.append(recorder.extension)
        } else {
            activityRecorder = nil
        }

        let settings = Settings(
            stream: Settings.Stream(maxRetries: 0),
            retry: Settings.Retry(enabled: false),
            progress: Settings.Progress(partialInterval: .milliseconds(50))
        )
        let harness = try await Harness.open(
            .memory, models: models, extensions: extensions, settings: settings, resume: false)

        defer {
            Task { try? await harness.close() }
        }

        // Writer ALWAYS runs on Hydrogen, never routed (§2.6).
        let agent = AgentChange(
            model: ModelRef(provider: ProviderID(Brain.provider), modelId: Brain.hydrogen.modelID),
            thinkingLevel: .medium
        )
        let conversation = try await harness.createConversation(agent: agent)
        toolCalls.expect(conversation.id, turn: SourceEntryID())
        activityRecorder?.expect(conversation.id, source: .writer, reference: nil)
        let events = try await harness.watchEvents(conversation.id)
        let submission = try await conversation.submit(prompt, whenBusy: .reject)
        let outcome = await TurnRunner.drive(
            submission, events: events, harness: harness, timeout: configuration.callTimeout, onProgress: { _ in })

        switch outcome {
        case .answered(_, let author, _):
            return (author ?? Brain.hydrogen.model, nil)
        case .timedOut:
            Task { try? await conversation.abort() }
            return (nil, "Writer timed out")
        case .failed(let detail):
            return (nil, detail)
        }
    }

    private static func coreCites(_ core: TopicNote?, _ id: SourceEntryID) -> Bool {
        guard let core else { return false }
        return LinksView.extractCitedEntryIDs(from: core.body).contains(id)
    }

    private func recordFailure(reason: String) -> WriterRunOutcome {
        statusValue.recordFailure(reason: reason)
        statusValue.save(to: configuration.source)
        return .failed(reason: reason, consecutiveFailures: statusValue.consecutiveFailures)
    }
}
