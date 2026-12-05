import CryptoKit
import Foundation
import PiDurableKit
import Synchronization
import ZweiConnectors
import ZweiDomain
import ZweiMemory
import ZweiSource

/// How one due Run ended.
public enum WorkflowRunOutcome: Hashable, Sendable {
    /// The Run wrote its Post (and maybe a Proposal under it).
    case posted(ZweiDomain.EntryID)
    /// Nothing worth posting.
    case quiet
    /// AI Studio stopped calls: this due time is settled without a Post or a catch-up Run.
    case missed
    /// The Run failed; another attempt is due at `retryAt` (nil if the claim could not be updated).
    case failed(reason: String, retryAt: Date?)
    /// The last attempt failed: this device posted the failure notice.
    case gaveUp(ZweiDomain.EntryID)
}

/// What a device's ``WorkflowRunner`` is doing right now, reported so the app can show a Run in progress.
public enum WorkflowRunActivity: Hashable, Sendable {
    /// How a Run ended, as far as the person watching needs to know.
    public enum Ending: Hashable, Sendable {
        /// It wrote its Post, which now shows in the Chat.
        case posted
        /// It found nothing worth posting.
        case quiet
        /// The attempt failed; another may follow, and the last one posts a failure notice.
        case failed
    }

    /// A Run of this Workflow started on this device.
    case started(workflowID: String, workflowName: String)
    /// The Run of this Workflow on this device ended.
    case ended(workflowID: String, ending: Ending)
}

/// Runs Workflows on their Schedule (§5.3–5.7, §5.9): one Run per due time, claimed through CloudKit so only one
/// device runs it, in a fresh throwaway context, ending in at most one Post.
///
/// **Context.** Each Run starts a new in-memory kit harness (nothing touches the Zwei file's kit tables, so it never
/// competes with the ``TurnRunner``'s harness; kit issue 5): Core, the Workflow's prompt and its unacknowledged
/// earlier Posts, with the Reader's tools to search Source and open notes and the read tools of the connectors the
/// Workflow may use. Compaction is off; a context past ``Configuration/contextCap`` tokens fails the Run.
///
/// **Brain.** A pinned Brain if the Workflow has one; otherwise Routing chooses between Lite and Hydrogen only.
///
/// **Output.** The Post carries the Run's tool results; its Item entries hang off tool calls pointing at it. Write
/// tools never run: every Write the model asks for is staged into one Proposal under the Post, and confirming it
/// acknowledges the Post. Unacknowledged earlier Posts are folded in and become Superseded.
public actor WorkflowRunner {
    /// About 64K tokens (§5.3).
    public static let defaultContextCap = 64_000
    /// What the model answers when a Run has nothing worth posting.
    public static let nothingToPost = "NOTHING_TO_POST"

    public enum WatchDevice: Sendable { case mac, iPhone }

    public struct Configuration: Sendable {
        public var source: SourceStore
        public var notes: any NoteStore
        /// Holds the Workflow claims (record type ``WorkflowClaimManager/recordType``).
        public var cloud: any MemoryCloudDatabase
        public var providers: TurnRunner.Configuration.Providers
        /// Chooses between Lite and Hydrogen for unpinned Runs. Defaults to Decision-1 over those two for `.gemini`
        /// and Hydrogen for `.scripted`.
        public var router: (any BrainRouter)?
        /// Connector read tools; a Run gets those of the connectors its Workflow may use, and nothing else.
        public var tools: [ChatTool]
        public var watchPoller: WatchPoller?
        public var watchDevice: WatchDevice
        /// Write tools, offered so a Run can propose; they never run inside a Run.
        public var writeRegistry: WriteToolRegistry?
        public var activity: ActivityStore?
        public var callTimeout: CallTimeout
        /// Tokens a Run's context may reach before the Run fails.
        public var contextCap: Int
        public var retryPolicy: WorkflowRetryPolicy
        public var claimDuration: TimeInterval
        public var renewalInterval: Duration
        /// A Run this long after its due time says in its Post that it was late.
        public var lateAfter: TimeInterval
        /// Runs start only this long after their due time. The Mac runs on time (0); the iPhone only catches up on
        /// overdue Runs, leaving the Mac its first go (§5.12).
        public var overdueAfter: TimeInterval
        public var calendar: Calendar
        public var clock: @Sendable () -> Date
        /// Told when a Run starts and ends on this device (scheduled and Watch Runs alike), awaited in order.
        public var onRunActivity: (@Sendable (WorkflowRunActivity) async -> Void)?

        public init(
            source: SourceStore, notes: any NoteStore = EmptyNoteStore(), cloud: any MemoryCloudDatabase,
            providers: TurnRunner.Configuration.Providers, router: (any BrainRouter)? = nil, tools: [ChatTool] = [],
            writeRegistry: WriteToolRegistry? = nil, activity: ActivityStore? = nil,
            callTimeout: CallTimeout = .standard, contextCap: Int = WorkflowRunner.defaultContextCap,
            retryPolicy: WorkflowRetryPolicy = WorkflowRetryPolicy(),
            claimDuration: TimeInterval = WorkflowClaim.defaultDuration,
            renewalInterval: Duration = WorkflowClaim.defaultRenewalInterval, lateAfter: TimeInterval = 15 * 60,
            overdueAfter: TimeInterval = 0, calendar: Calendar = .current, clock: @escaping @Sendable () -> Date = Date.init,
            watchPoller: WatchPoller? = nil, watchDevice: WatchDevice = .mac,
            onRunActivity: (@Sendable (WorkflowRunActivity) async -> Void)? = nil
        ) {
            self.source = source
            self.notes = notes
            self.cloud = cloud
            self.providers = providers
            self.router = router
            self.tools = tools
            self.watchPoller = watchPoller
            self.watchDevice = watchDevice
            self.writeRegistry = writeRegistry
            self.activity = activity
            self.callTimeout = callTimeout
            self.contextCap = contextCap
            self.retryPolicy = retryPolicy
            self.claimDuration = claimDuration
            self.renewalInterval = renewalInterval
            self.lateAfter = lateAfter
            self.overdueAfter = overdueAfter
            self.calendar = calendar
            self.clock = clock
            self.onRunActivity = onRunActivity
        }
    }

    private let configuration: Configuration
    private let claims: WorkflowClaimManager
    private let router: any BrainRouter
    private let spendMonitor: SpendMonitor
    private var isRunning = false

    public init(_ configuration: Configuration) {
        self.configuration = configuration
        claims = WorkflowClaimManager(cloud: configuration.cloud)
        spendMonitor = SpendMonitor(source: configuration.source, activity: configuration.activity, clock: configuration.clock)
        if let router = configuration.router {
            self.router = router
        } else {
            switch configuration.providers {
            case .gemini(let apiKey, let baseURL):
                router = Decision1Router(apiKey: apiKey, baseURL: baseURL, availableBrains: [.lite, .hydrogen])
            case .scripted:
                router = FixedBrainRouter(.hydrogen)
            }
        }
    }

    /// The Workflows in force, folded from Source.
    public nonisolated func workflows() -> [Workflow] {
        WorkflowCatalog((try? configuration.source.entries(ofKinds: [.workflowDraft, .workflowConfirm])) ?? [])
            .workflows
    }

    /// The earliest due time of any Workflow in force strictly after `date`: when the iPhone's background task may
    /// next find work (§5.12).
    public nonisolated func nextDueTime(after date: Date) -> Date? {
        workflows().filter { !$0.isPaused }
            .compactMap { $0.schedule?.nextDue(after: date, calendar: configuration.calendar) }
            .min()
    }

    /// The Post id for a Workflow's due time: the same on every device, so a Run is never posted twice (§5.10).
    public static func postID(workflowID: String, due: Date) -> ZweiDomain.EntryID {
        let key = "zwei.workflow.post|\(workflowID)|\(Int64((due.timeIntervalSince1970 * 1000).rounded()))"
        return deterministicPostID(key)
    }

    /// The same set of Item versions in a Watch batch names the same Post on every device.
    public static func postID(workflowID: String, batch: [WatchHandled]) -> ZweiDomain.EntryID {
        let components = [workflowID] + Set(batch).sorted {
            ($0.key, $0.version) < ($1.key, $1.version)
        }.flatMap { [$0.key, $0.version] }
        let key = "zwei.watch.post|" + components.map { "\($0.utf8.count):\($0)" }.joined()
        return deterministicPostID(key)
    }

    private static func deterministicPostID(_ key: String) -> ZweiDomain.EntryID {
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
                bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
        return SourceEntryID(uuid)
    }

    /// Runs every Workflow that is due now and that this device can claim. Returns one outcome per Run it ran.
    @discardableResult
    public func runDue() async -> [WorkflowRunOutcome] {
        guard !isRunning else { return [] }
        isRunning = true
        defer { isRunning = false }
        var outcomes: [WorkflowRunOutcome] = []
        for workflow in workflows() {
            let now = configuration.clock()
            guard let due = workflow.dueTime(at: now, calendar: configuration.calendar),
                now.timeIntervalSince(due) >= configuration.overdueAfter
            else { continue }
            if let outcome = await runIfClaimed(workflow, due: due) { outcomes.append(outcome) }
        }
        return outcomes
    }

    /// Polls active Watches once; callers control the device's polling cadence.
    @discardableResult
    public func pollWatches() async -> [WorkflowRunOutcome] {
        guard !isRunning, let poller = configuration.watchPoller else { return [] }
        isRunning = true
        defer { isRunning = false }
        var outcomes: [WorkflowRunOutcome] = []
        for workflow in workflows() where !workflow.isPaused {
            guard let watch = workflow.watch, watch.isSupported else { continue }
            let now = configuration.clock()
            if configuration.watchDevice == .iPhone,
               let existing = try? await claims.fetch(workflowID: workflow.id),
               let state = existing.watchState, state.service == watch.service, state.filter == watch.filter && state.account == watch.account,
               let last = state.lastMacPollAt, now.timeIntervalSince(last) < 300 { continue }
            let claim: WorkflowClaim
            do {
                guard case .claimed(let held) = try await claims.tryClaim(workflowID: workflow.id, due: now,
                    by: configuration.source.device, now: now, duration: configuration.claimDuration, preserveUnfinished: true) else { continue }
                claim = held
            } catch { continue }
            let active = Mutex(claim)
            let claims = claims
            let configuration = configuration
            let renewer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: configuration.renewalInterval)
                    if Task.isCancelled { break }
                    let current = active.withLock { $0 }
                    if let renewed = try? await claims.renew(current, now: configuration.clock(), duration: configuration.claimDuration) {
                        active.withLock { $0 = renewed }
                    }
                }
            }
            let prior = claim.watchState.flatMap { state in
                state.service == watch.service && state.filter == watch.filter && state.account == watch.account ? state : nil
            }
            let pending = claim.watchPending.flatMap { saved in
                saved.spec.service == watch.service && saved.spec.filter == watch.filter && saved.spec.account == watch.account ? saved : nil
            }
            let batch: WatchPollBatch
            do {
                if let pending {
                    batch = WatchPollBatch(items: pending.items, cursor: pending.cursor)
                } else {
                    batch = try await poller.poll(watch, cursor: prior?.cursor)

                _ = try? configuration.activity?.record(ActivityCall(startedAt: now, device: configuration.source.device,
                    kind: .connector(service: watch.service, operation: "poll"),
                    source: .watch(workflowID: workflow.id, workflowName: workflow.name), reference: .watch(workflow.id),
                    latencyMs: Int(configuration.clock().timeIntervalSince(now) * 1000)))
                }
            } catch {
                renewer.cancel()
                await renewer.value
                _ = try? configuration.activity?.record(ActivityCall(startedAt: now, device: configuration.source.device,
                    kind: .connector(service: watch.service, operation: "poll"),
                    source: .watch(workflowID: workflow.id, workflowName: workflow.name), reference: .watch(workflow.id),
                    latencyMs: Int(configuration.clock().timeIntervalSince(now) * 1000), outcome: .failed(reason: "poll failed")))
                _ = try? await claims.fail(active.withLock { $0 }, now: configuration.clock(), policy: configuration.retryPolicy)
                continue
            }
            var state = prior ?? WatchState(service: watch.service, filter: watch.filter, account: watch.account)
            let fresh: [(ItemDraft, WatchHandled)] = batch.items.map { item in
                let version = ItemContent.make(service: item.service, serviceID: item.serviceID, fullText: item.fullText, url: item.url).versionID.rawValue
                return (item, WatchHandled(key: "\(item.service.rawValue):\(item.serviceID)", version: version))
            }.filter { !state.handled.contains($0.1) }
            state.cursor = batch.cursor
            if configuration.watchDevice == .mac && pending == nil { state.lastMacPollAt = now }
            guard !fresh.isEmpty else {
                renewer.cancel()
                await renewer.value
                try? await claims.finish(active.withLock { $0 }, now: configuration.clock(), watchState: state)
                continue
            }
            renewer.cancel()
            await renewer.value
            var settledState = state
            for (_, handled) in fresh {
                settledState.handled.removeAll { $0.key == handled.key }
                settledState.handled.append(handled)
            }
            if spendMonitor.isAIStudioStopped || (pending != nil && spendMonitor.aiStudioStopIntervals.contains(where: { $0.start <= claim.dueAt && claim.dueAt < $0.end })) {
                do {
                    try await claims.finish(active.withLock { $0 }, now: configuration.clock(), watchState: settledState, missed: true)
                    outcomes.append(.missed)
                } catch { outcomes.append(.failed(reason: "Watch could not settle", retryAt: nil)) }
                continue
            }
            if pending == nil {
                do {
                    let staged = try await claims.stageWatch(active.withLock { $0 }, pending: WatchPending(spec: watch, cursor: batch.cursor, items: batch.items))
                    active.withLock { $0 = staged }
                } catch { continue }
            }
            let runRenewer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: configuration.renewalInterval)
                    if Task.isCancelled { break }
                    let current = active.withLock { $0 }
                    if let renewed = try? await claims.renew(current, now: configuration.clock(), duration: configuration.claimDuration) {
                        active.withLock { $0 = renewed }
                    }
                }
            }
            let postID = Self.postID(workflowID: workflow.id, batch: fresh.map(\.1))
            if (try? configuration.source.entry(postID)) != nil {
                runRenewer.cancel()
                await runRenewer.value
                try? await claims.finish(active.withLock { $0 }, now: configuration.clock(), watchState: settledState)
                continue
            }
            let result = await execute(workflow, claim: claim, postID: postID, matched: fresh.map(\.0))
            runRenewer.cancel()
            await runRenewer.value
            let held = active.withLock { $0 }
            switch result {
            case .post(let draft, let proposal):
                do {
                    let post = try configuration.source.append(draft)
                    if var proposal { proposal.target = post.id; try configuration.source.append(proposal) }
                    try await claims.finish(held, now: configuration.clock(), watchState: settledState)
                    outcomes.append(.posted(post.id))
                } catch { outcomes.append(.failed(reason: "Watch could not settle", retryAt: nil)) }
            case .quiet:
                do { try await claims.finish(held, now: configuration.clock(), watchState: settledState); outcomes.append(.quiet) }
                catch { outcomes.append(.failed(reason: "Watch could not settle", retryAt: nil)) }
            case .failed(let reason):
                outcomes.append(await fail(workflow, due: claim.dueAt, claim: held, reason: reason,
                    postID: postID, watchState: settledState))
            }
        }
        return outcomes
    }

    private func runIfClaimed(_ workflow: Workflow, due: Date) async -> WorkflowRunOutcome? {
        let source = configuration.source
        let claim: WorkflowClaim
        do {
            guard
                case .claimed(let claimed) = try await claims.tryClaim(
                    workflowID: workflow.id, due: due, by: source.device, now: configuration.clock(),
                    duration: configuration.claimDuration)
            else { return nil }
            claim = claimed
        } catch {
            return nil
        }
        if spendMonitor.isAIStudioStopped || spendMonitor.aiStudioStopIntervals.contains(where: { $0.start <= due && due < $0.end }) {
            try? await claims.finish(claim, now: configuration.clock(), missed: true)
            return .missed
        }
        let postID = Self.postID(workflowID: workflow.id, due: due)
        if (try? source.entry(postID)) != nil {
            // Another device's Post for this due time has already synced in.
            try? await claims.finish(claim, now: configuration.clock())
            return nil
        }

        let active = Mutex(claim)
        let claims = claims
        let configuration = configuration
        let renewer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: configuration.renewalInterval)
                if Task.isCancelled { break }
                let current = active.withLock { $0 }
                if let renewed = try? await claims.renew(
                    current, now: configuration.clock(), duration: configuration.claimDuration)
                {
                    active.withLock { $0 = renewed }
                }
            }
        }
        let result = await execute(workflow, claim: claim, postID: postID)
        renewer.cancel()
        let held = active.withLock { $0 }
        let now = configuration.clock()

        switch result {
        case .post(let draft, let proposal):
            do {
                let post = try source.append(draft)
                if var proposal {
                    proposal.target = post.id
                    try source.append(proposal)
                }
                try? await claims.finish(held, now: now)
                return .posted(post.id)
            } catch {
                return await fail(workflow, due: due, claim: held, reason: "Source: \(error.localizedDescription)")
            }
        case .quiet:
            try? await claims.finish(held, now: now)
            return .quiet
        case .failed(let reason):
            return await fail(workflow, due: due, claim: held, reason: reason)
        }
    }

    private func fail(
        _ workflow: Workflow, due: Date, claim: WorkflowClaim, reason: String,
        postID: SourceEntryID? = nil, watchState: WatchState? = nil
    ) async -> WorkflowRunOutcome {
        let now = configuration.clock()
        do {
            let kind = GeminiErrorClassifier.classify(reason)
            if kind == .quotaExhausted || (kind == .rateLimited && claim.lastFailureKind == "rateLimited") {
                spendMonitor.recordAIStudioStop(detail: reason, kind: kind)
                try await claims.finish(claim, now: now, watchState: watchState, missed: true)
                return .missed
            }
            if claim.attempts >= configuration.retryPolicy.maxAttempts {
                let id = postID ?? Self.postID(workflowID: workflow.id, due: due)
                // Persist the deterministic failure Post before settling the claim: a crash can safely retry
                // this batch and find its Post, but must never finish a batch whose notice was lost.
                if try configuration.source.entry(id) == nil {
                    try configuration.source.append(NewEntry(
                        kind: .post, text: "\(workflow.name): Run failed. \(reason)",
                        post: PostPayload(workflowID: workflow.id, workflowName: workflow.name, isFailure: true,
                            runID: id.description, dueAt: due, attempt: claim.attempts), id: id))
                }
                try await claims.finish(claim, now: now, watchState: watchState)
                return .gaveUp(id)
            }
            switch try await claims.fail(claim, now: now, policy: configuration.retryPolicy, failureKind: String(describing: kind)) {
            case .willRetry(let at): return .failed(reason: reason, retryAt: at)
            case .gaveUp: return .failed(reason: reason, retryAt: nil)
            }
        } catch {
            return .failed(reason: reason, retryAt: nil)
        }
    }

    // MARK: One Run

    private enum RunResult {
        case post(NewEntry, proposal: NewEntry?)
        case quiet
        case failed(String)
    }

    /// One Run, reported to ``Configuration/onRunActivity`` as it starts and ends.
    private func execute(_ workflow: Workflow, claim: WorkflowClaim, postID: SourceEntryID, matched: [ItemDraft] = []) async -> RunResult {
        await configuration.onRunActivity?(.started(workflowID: workflow.id, workflowName: workflow.name))
        let result = await performRun(workflow, claim: claim, postID: postID, matched: matched)
        let ending: WorkflowRunActivity.Ending =
            switch result {
            case .post: .posted
            case .quiet: .quiet
            case .failed: .failed
            }
        await configuration.onRunActivity?(.ended(workflowID: workflow.id, ending: ending))
        return result
    }

    private func performRun(_ workflow: Workflow, claim: WorkflowClaim, postID: SourceEntryID, matched: [ItemDraft] = []) async -> RunResult {
        let source = configuration.source
        let now = configuration.clock()
        let due = claim.dueAt
        // One late Run covers every Schedule time since the last settled one (or since the Workflow began).
        let coveredSince = [claim.previousDueAt, workflow.activeSince].compactMap { $0 }.max()
        let stoppedIntervals = spendMonitor.aiStudioStopIntervals
        let covered =
            coveredSince.flatMap {
                workflow.schedule?.dueTimes(after: $0, through: due, calendar: configuration.calendar).filter { due in
                    !stoppedIntervals.contains { $0.start <= due && due < $0.end }
                }.count
            } ?? 1
        let runID = postID.description
        let earlier = ChatTimeline(
            (try? source.entries(ofKinds: [.post, .reaction, .postAcknowledge, .proposal, .proposalConfirm])) ?? []
        ).unacknowledgedPosts(ofWorkflow: workflow.id)
        let wasLate = now.timeIntervalSince(due) >= configuration.lateAfter
        var prompt = Self.prompt(
            workflow: workflow, core: try? configuration.notes.core(), earlier: earlier, due: due, wasLate: wasLate,
            covered: covered, now: now, timeZone: configuration.calendar.timeZone)
        if !matched.isEmpty {
            prompt += "\n\n## Items matched by this Watch\n" + matched.map { "### \($0.title)\n\($0.fullText)" }.joined(separator: "\n\n")
        }

        // Tools: the Reader's, the Workflow's connectors' reads, and their Writes (staged, never run).
        let allowed = Set(workflow.connectors.map { $0.lowercased() })
        func permitted(_ tool: ChatTool) -> Bool {
            // Only connector tools of the Workflow's connectors: never the Chat's own tools (drafting Workflows).
            if tool.name == "google_list_accounts" { return allowed.contains("gmail") || allowed.contains("calendar") }
            guard let service = ActivityRecorder.connectorService(for: tool.name) else { return false }
            return allowed.contains(service)
        }
        var chatTools = ReaderTools.make(source: source, notes: configuration.notes)
        chatTools += configuration.tools.filter(permitted).map { tool in
            guard let account = workflow.selectedGoogleAccount,
                tool.parameters[GoogleReadTools.accountArgument] != nil, !tool.isWrite
            else { return tool }
            var scoped = tool
            scoped.description += " This Workflow reads Google account \(account)."
            scoped.execute = { arguments, context in
                var arguments = arguments
                arguments[GoogleReadTools.accountArgument] = account
                return try await tool.execute(arguments, context)
            }
            return scoped
        }
        if let registry = configuration.writeRegistry {
            let names = Set(chatTools.map(\.name))
            chatTools += registry.tools(now: configuration.clock).filter { permitted($0) && !names.contains($0.name) }
        }
        if chatTools.contains(where: { ActivityRecorder.connectorService(for: $0.name) != nil }) {
            chatTools.append(ReadItemTool.make(source: source))
        }

        // The cap: the starting context, then every tool result, then what the model reports it was sent.
        let cap = configuration.contextCap
        let budget = Mutex(Self.estimatedTokens(prompt + Self.guidance + chatTools.map(\.description).joined()))
        let capExceeded = Mutex(false)
        if budget.withLock({ $0 }) > cap { return .failed(Self.capFailure(cap)) }
        chatTools = chatTools.map { tool in
            var counted = tool
            let execute = tool.execute
            counted.execute = { arguments, context in
                let output = try await execute(arguments, context)
                let added = Self.estimatedTokens(
                    output.text + output.items.map { [$0.title, $0.preview].compactMap { $0 }.joined() }.joined())
                let total = budget.withLock { $0 += added; return $0 }
                if total > cap {
                    capExceeded.withLock { $0 = true }
                    throw WorkflowRunError.contextCapReached
                }
                return output
            }
            return counted
        }

        let brain: Brain
        // Runs use Gemini Brains only: a Private pin (synced from elsewhere) is routed like no pin.
        if let pinned = workflow.pinnedBrain, pinned.isGemini {
            brain = pinned
        } else {
            let startedAt = configuration.clock()
            let start = ContinuousClock.now
            let routed: Brain
            let outcome: CallOutcome
            var routingStop: String?
            do {
                routed = try await router.route(message: workflow.prompt, recentEntries: [])
                outcome = .succeeded
            } catch {
                routed = Decision1Router.fallbackBrain
                outcome = .failed(reason: "routing_failed")
                if case Decision1Error.httpError(let status, let body) = error {
                    let detail = "\(status) \(body)"
                    if GeminiErrorClassifier.classify(detail) == .quotaExhausted { routingStop = detail }
                }
            }
            _ = try? configuration.activity?.record(ActivityCall(
                startedAt: startedAt, device: source.device, kind: .routing, source: .routing,
                reference: .run(runID), estimatedCostUSD: 0,
                latencyMs: ActivityRecorder.elapsedMs(since: start), outcome: outcome))
            if let routingStop { return .failed(routingStop) }
            brain = routed == .neon || !routed.isGemini ? .hydrogen : routed
        }

        do {
            let models = Models(
                credentials: InMemoryCredentialStore(), builtinProviders: false, catalog: nil, runtime: .shared)
            let scripted: [ScriptedProvider]
            switch configuration.providers {
            case .gemini(let apiKey, let baseURL):
                scripted = []
                try await models.register(GeminiProvider.provider(apiKey: apiKey, baseURL: baseURL))
            case .scripted(let providers):
                scripted = providers
                for provider in providers { try await provider.install(into: models) }
            }
            let toolCalls = ToolCalls()
            let activityRecorder = configuration.activity.map { store in
                ActivityRecorder(
                    store: store,
                    spendMonitor: SpendMonitor(source: source, activity: store, budgetProvider: nil),
                    clock: configuration.clock)
            }
            let callSource = CallSource.workflow(id: workflow.id, name: workflow.name)
            let writes = TurnWriteCoordinator(tools: chatTools, registry: configuration.writeRegistry,
                                              workflowGoogleAccount: workflow.selectedGoogleAccount)
            let kitTools = chatTools.map {
                $0.kitTool(
                    calls: toolCalls, source: source, activity: activityRecorder, writes: writes,
                    callSource: callSource, callReference: .run(runID), runAttempt: claim.attempts)
            }
            let usage = Mutex((input: 0, output: 0, cached: 0, peakInput: 0))
            var sections = [
                PromptSection("run-guidance", tag: false, text: Self.guidance),
                PromptSection("reader-guidance", tag: false, text: ReaderTools.guidance),
                PromptSection("items-guidance", tag: false, text: ReadItemTool.guidance),
            ]
            if chatTools.contains(where: { $0.name == "reminders_create" }) {
                // A Run may end its Post with suggested Reminders, for commitments its reads turned up.
                sections.append(
                    PromptSection(
                        "reminders-suggestions", tag: false, text: WriteToolRegistry.runReminderSuggestionGuidance))
            }
            let extensions = [
                Extension(
                    "zwei-workflow-run", tools: kitTools,
                    sections: sections,
                    hooks: [
                        Hook.beforeTool { call, context in await writes.beforeTool(call, context: context) },
                        Hook.beforeRequest { _, context in
                            activityRecorder?.markRequestStart(in: context.conversationId)
                            return nil
                        },
                        Hook.afterResponse { message, context in
                            let override = scripted.first { $0.id == message.provider.rawValue }?.takeDeliveredUsage()
                            let input = override?.input ?? message.usage.input
                            let output = override?.output ?? message.usage.output
                            let cached = override?.cached ?? message.usage.cacheRead
                            usage.withLock {
                                $0.input += input
                                $0.output += output
                                $0.cached += cached
                                $0.peakInput = max($0.peakInput, input + cached)
                            }
                            activityRecorder?.recordModelResponse(
                                message, usageOverride: override, in: context.conversationId)
                        },
                    ]),
            ]
            let settings = Settings(
                stream: Settings.Stream(maxRetries: 0),
                retry: Settings.Retry(enabled: false),
                compaction: Settings.Compaction(enabled: false),
                progress: Settings.Progress(partialInterval: .milliseconds(50)))
            let harness = try await Harness.open(
                .memory, models: models, extensions: extensions, settings: settings, resume: false)
            defer { Task { try? await harness.close() } }

            let conversation = try await harness.createConversation(
                agent: AgentChange(
                    model: ModelRef(provider: ProviderID(Brain.provider), modelId: brain.modelID),
                    thinkingLevel: .medium))
            toolCalls.expect(conversation.id, turn: postID)
            activityRecorder?.expect(conversation.id, source: callSource, reference: .run(runID))
            writes.beginTurn(conversation: conversation.id, turnID: postID, userMessage: "")
            let events = try await harness.watchEvents(conversation.id)
            let submission = try await conversation.submit(prompt, whenBusy: .reject)
            let outcome = await TurnRunner.drive(
                submission, events: events, harness: harness, timeout: configuration.callTimeout,
                onProgress: { _ in })
            let (staged, _) = writes.takeTurnWriteArtifacts(in: conversation.id)
            let captured = toolCalls.takeResults(conversation.id)
            let totals = usage.withLock { $0 }

            if capExceeded.withLock({ $0 }) || totals.peakInput > cap { return .failed(Self.capFailure(cap)) }
            switch outcome {
            case .timedOut:
                Task { try? await conversation.abort() }
                return .failed("The model took too long to answer")
            case .failed(let detail):
                return .failed(detail)
            case .answered(let text, let author, _):
                spendMonitor.recordGeminiSuccess()
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let quiet = trimmed.isEmpty || trimmed == Self.nothingToPost
                if quiet && staged.isEmpty { return .quiet }
                let answeredBrain = author?.brain ?? brain
                let metadata = TurnMetadata(
                    origin: workflow.pinnedBrain == nil ? .routed : .forced,
                    inputTokens: totals.input > 0 ? totals.input : nil,
                    outputTokens: totals.output > 0 ? totals.output : nil,
                    cachedTokens: totals.cached > 0 ? totals.cached : nil,
                    estimatedCostUSD: GeminiPricing.estimateCostUSD(
                        brain: answeredBrain, inputTokens: totals.input, outputTokens: totals.output,
                        cachedTokens: totals.cached))
                let post = NewEntry(
                    kind: .post,
                    text: quiet ? TurnRunner.summarizeProposal(staged) : text,
                    author: author ?? brain.model,
                    toolResults: captured.results,
                    citations: captured.citations,
                    turn: metadata,
                    post: PostPayload(
                        workflowID: workflow.id, workflowName: workflow.name, runID: runID, dueAt: due,
                        supersedes: earlier.isEmpty ? nil : earlier.map(\.id), wasLate: wasLate ? true : nil,
                        attempt: claim.attempts, coveredDueTimes: covered > 1 ? covered : nil,
                        hasProposal: staged.isEmpty ? nil : true),
                    id: postID)
                let proposal =
                    staged.isEmpty
                    ? nil
                    : NewEntry(
                        kind: .proposal, target: postID, text: TurnRunner.summarizeProposal(staged),
                        proposal: ProposalPayload(writes: staged, turnID: postID))
                return .post(post, proposal: proposal)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: Prompt

    static let guidance = """
        For Gmail searches and Calendar listings, pass an empty account to read every connected account unless the
        Workflow explicitly names an account. Carry the account from any result into follow-up lookups.
        You are running one of the user's Workflows on its own, with nobody watching. Do what the Workflow asks and \
        write the Post the user will read in their Chat: short, specific, with links where you have them. Write it as \
        your final answer. If there is genuinely nothing worth telling the user, answer exactly \(nothingToPost). You \
        cannot change anything in any service: a Write tool you call is not run but added to one Proposal under your \
        Post, for the user to confirm. Fold anything still relevant from your earlier unacknowledged Posts into this one.
        """

    static func prompt(
        workflow: Workflow, core: TopicNote?, earlier: [SourceEntry], due: Date, wasLate: Bool, covered: Int = 1,
        now: Date? = nil, timeZone: TimeZone = .current
    ) -> String {
        let time = ISO8601DateFormatter()
        var sections: [String] = []
        if let core, !core.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("## Core\n\(core.body)")
        }
        sections.append("## Workflow: \(workflow.name) (\(workflow.triggerSummary))\n\(workflow.prompt)")
        if let account = workflow.selectedGoogleAccount {
            sections.append("This Workflow uses Google account \(account).")
        }
        if !earlier.isEmpty {
            let list = earlier.map { "### Post of \(time.string(from: $0.writtenAt))\n\($0.text)" }
            sections.append(
                "## Your earlier Posts the user has not acknowledged (fold them into this one)\n"
                    + list.joined(separator: "\n\n"))
        }
        var when = "This Run is for \(time.string(from: due))."
        if let now {
            // The current time in words, so "today", "Friday" or "overdue" resolve as the user means them.
            when = TurnRunner.currentTimeNote(now, timeZone: timeZone) + "\n" + when
        }
        if wasLate {
            when += " It is running late (the Mac was asleep or off): say so briefly in the Post."
        }
        if covered > 1 {
            when += " It covers \(covered) scheduled times missed since the last Run: cover all of them in this one Post."
        }
        sections.append(when)
        return sections.joined(separator: "\n\n")
    }

    static func estimatedTokens(_ text: String) -> Int { (text.utf8.count + 3) / 4 }

    static func capFailure(_ cap: Int) -> String {
        "The Run's context passed its \(cap / 1000 > 0 ? "\(cap / 1000)K" : "\(cap)")-token cap"
    }
}

enum WorkflowRunError: Error, LocalizedError {
    case contextCapReached

    var errorDescription: String? { "The Run's context is full; stop calling tools." }
}
