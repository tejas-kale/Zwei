import AuthenticationServices
import Foundation
import Observation
import UserNotifications
#if os(macOS)
    import AppKit
#endif
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiMemory
import ZweiSource

/// The views' state: a window of Source plus the Turn runner's events folded onto it. Views read it and call its
/// intents; it never decides anything itself.
///
/// The Chat is a view of Source: it opens on the newest ``pageSize`` entries and loads older pages as you scroll up.
/// The runner opens once a Gemini key is in the Keychain; until then the Chat shows Source but cannot send.
@MainActor @Observable
final class AppModel {
    private static weak var runningModel: AppModel?
    /// Entries loaded per page.
    static let pageSize = 100

    /// A pending jump-to-entry request from the palette (nonce lets repeated jumps to the same entry scroll again).
    struct JumpRequest: Equatable {
        enum Style: Equatable {
            /// Centre the entry and highlight it briefly (the palette, an Alert, a link).
            case entry
            /// Open the Chat with the first new Post near the top, under its divider, without a highlight.
            case firstNewPost
        }

        let entryID: EntryID
        var style: Style = .entry
        let nonce = UUID()
    }

    /// The new Posts in Source: unacknowledged Posts written after the last message (``ChatTimeline/newPosts``).
    struct NewPosts: Equatable {
        /// The first new Post, where the Chat opens and the divider goes.
        let firstID: EntryID
        let count: Int
    }

    /// The loaded window of Source, in Source order (oldest first).
    private(set) var window: [SourceEntry] = [] {
        didSet { cachedTimeline = nil }
    }
    @ObservationIgnored private var cachedTimeline: ChatTimeline?
    /// Whether Source has entries before ``window``.
    private(set) var hasOlder = false
    /// Whether Source has entries after ``window`` (true when jumped to an older date or search result).
    private(set) var hasNewer = false
    /// Pending scroll target after jumping from the palette.
    private(set) var jumpRequest: JumpRequest?
    /// The new Posts across all of Source, or nil when there are none (the Chat then opens at the end).
    private(set) var newPosts: NewPosts?
    @ObservationIgnored private var newPostIDs: Set<EntryID> = []
    /// Set while Zwei is not in front: the new Posts when it left, so returning moves the Chat only if a Post
    /// arrived meanwhile.
    @ObservationIgnored private var isAway = false
    @ObservationIgnored private var newPostIDsWhenLeft: Set<EntryID> = []
    /// Whether an explicit jump (an Alert, the palette, a link) happened since Zwei left the front: it wins over
    /// reopening at the first new Post.
    @ObservationIgnored private var jumpedSinceLeft = false
    /// A `zwei://` link opened before Source was, shown once it is.
    private var pendingLink: ZweiLink?
    /// Entry selected via "Show in Library", for the Library screen to focus once it lands.
    var libraryFocusEntryID: EntryID?
    /// The reply of the Turn running on this device, if any.
    private(set) var inFlight: InFlightReply?
    /// The tool the running Turn called last, named as the engine names it; nil once the reply ends.
    private(set) var activeToolName: String?
    /// The last intent that failed, for an alert.
    var lastError: String?
    /// Claim state shown before the other device's Confirm and result entries reach Source.
    private(set) var proposalsClaimedElsewhere: [EntryID: ProposalState] = [:]
    /// Whether Source is open (the Chat can show).
    private(set) var isReady = false
    /// Whether a Gemini key is saved. Without one the Chat cannot send.
    private(set) var hasGeminiKey = false
    /// Which connections are not set up.
    private(set) var missingSetup: [SetupGap] = []
    /// Whether X OAuth tokens are currently stored in the Keychain.
    private(set) var isXConnected = false
    /// Whether a GitHub Personal Access Token is currently stored in the Keychain.
    private(set) var isGitHubConnected = false
    /// Current memory Writer status (shown at the foot of the Library screen).
    private(set) var writerStatus = WriterStatus()

    /// Settings state owned by `AppModel` and persisted to `UserDefaults`.
    private(set) var gmailClientIDText: String
    private(set) var xClientIDText: String
    private(set) var xPostsReadCap: Int
    private(set) var monthlyBudgetText: String
    /// "Memory in prompt": where Core sits in each Turn's working context.
    private(set) var corePlacement: CorePlacement
    /// Minutes idle after which the next Turn counts as cold and compacts first.
    private(set) var cacheIdleMinutes: Int
    /// Incremented whenever Activity or Budget changes so Spend views refresh.
    private(set) var activityRevision: Int = 0
    /// Incremented whenever Topic notes, Core or Writer status change so Library views refresh.
    private(set) var notesRevision: Int = 0
    /// Number of Posts and Proposals in the Needs you tray.
    private(set) var needsYouCount = 0
    #if os(macOS)
        private(set) var menuNeedsYou = MenuBarProjection.NeedsYou(posts: [], openProposals: [])
        private var latestRunPosts: [String: MenuBarProjection.RunPost] = [:]
        private(set) var openChatRequest: UUID?
    #endif

    private let alertDelegate = PostAlertDelegate.shared
    private var source: SourceStore?
    private var activity: ActivityStore?
    private var sync: SourceSync?
    private var activitySync: ActivitySync?
    private var memoryCloud: (any MemoryCloudDatabase)?
    private var memoryNotes: MemoryNoteStore?
    private var memoryWriter: MemoryWriter?
    private var sourceListener: Task<Void, Never>?
    private var activityListener: Task<Void, Never>?
    private var engine: TurnRunner?
    /// Workflows in force (§5), folded from Source.
    private(set) var workflows: [Workflow] = []
    private var workflowCatalog = WorkflowCatalog([])
    /// The Mac's login item, which keeps Zwei in the menu bar to run Workflows (§5.7).
    private(set) var loginItemStatus: LoginItemStatus = .unavailable
    private var workflowRunner: WorkflowRunner?
    private var workflowLoop: Task<Void, Never>?
    /// Workflow Runs on this device in progress, or just ended without a Post, shown in the Chat.
    private(set) var workflowRuns: [WorkflowRunStatus] = []
    private var macPresenceLoop: Task<Void, Never>?
    private var makeConfiguration: ((SourceStore, String) -> TurnRunner.Configuration)?
    private var listener: Task<Void, Never>?
    private let geminiKeyStore: any GeminiKeyStore
    private let alertDelivery: PostAlertDelivery
    /// The Chat composer's draft and dictation into it.
    let composer: Composer
    private let webAuthSession = WebAuthSession()
    /// Google OAuth client (Gmail + Calendar; tokens kept only in the Keychain, synced through iCloud Keychain).
    private let googleAccounts: GoogleAccounts
    /// Read-only Gmail client used by the Gmail tools.
    private let gmailClient: any GmailClient
    /// Google Calendar REST API v3 client sharing the Gmail connector's OAuth project (no EventKit).
    private let calendarClient: any CalendarClient
    private(set) var isGmailConnected = false
    private(set) var googleConnections: [GoogleAccounts.Connection] = []
    private(set) var isConnectingGmail = false
    /// Apple Reminders on EventKit (in the app, not the package). Asks for full access only when you connect it.
    private let remindersClient = EventKitRemindersClient()
    /// Reminders access as Settings → Connectors shows it.
    private(set) var remindersAccess: RemindersAccess = .notConnected
    private(set) var isConnectingReminders = false
    /// Lists Zwei may write to, for the Zwei list picker (empty until Reminders is connected).
    private(set) var remindersLists: [RemindersList] = []
    /// The Zwei list chosen in Settings, by its id on this device.
    private(set) var remindersZweiListID: String? = AppModel.savedRemindersZweiListID
    /// The default nudge time, in minutes after midnight.
    private(set) var remindersNudgeMinutes: Int = AppModel.savedRemindersNudgeMinutes

    init(
        geminiKeyStore: any GeminiKeyStore = KeychainGeminiKeyStore(), alertDelivery: PostAlertDelivery = .live,
        transcriber: any Transcriber = SpeechAnalyzerTranscriber(),
        localModel: (any LocalModelRuntime)? = nil,
        localModelManager: LocalModelManager? = nil
    ) {
        self.localModel = localModel
        self.localModelManager = localModelManager
        self.localModelState = localModelManager?.state ?? .notDownloaded
        self.isPrivateOn = UserDefaults.standard.bool(forKey: Self.privateOnKey)
        let defaults = UserDefaults.standard
        self.gmailClientIDText = defaults.string(forKey: Self.gmailClientIDKey) ?? ""
        self.xClientIDText = defaults.string(forKey: Self.xClientIDKey) ?? ""
        let savedCap = defaults.integer(forKey: Self.xPostsReadCapKey)
        self.xPostsReadCap = savedCap > 0 ? savedCap : XTools.defaultPostsReadCap
        let savedBudget = defaults.double(forKey: Self.monthlyBudgetUSDKey)
        self.monthlyBudgetText = savedBudget > 0 ? Self.formatBudgetInput(savedBudget) : ""
        self.corePlacement = Self.savedCorePlacement
        self.cacheIdleMinutes = Self.savedCacheIdleMinutes
        self.geminiKeyStore = geminiKeyStore
        self.alertDelivery = alertDelivery
        self.composer = Composer(transcriber: transcriber)

        let oauth = GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: Self.gmailClientID),
            tokenStore: KeychainGmailTokenStore(service: "com.tejaskale.zwei.gmail", synchronizable: true))
        self.googleAccounts = GoogleAccounts(legacyClientID: Self.gmailClientID)
        self.gmailClient = HTTPGmailClient(oauth: oauth)
        self.calendarClient = HTTPCalendarClient(oauth: oauth)
        localModelManager?.onStateChange = { [weak self] state in self?.localModelState = state }
    }

    /// Opens Source, shows its newest page, and opens the runner if a Gemini key is saved.
    func start(
        source openSource: () throws -> SourceStore,
        configuration: @escaping (SourceStore, String) -> TurnRunner.Configuration
    ) async {
        guard source == nil else { return }
        do {
            let source = try openSource()
            self.source = source
            Self.runningModel = self
            let activity = try ActivityStore.open(at: source.url, device: source.device)
            _ = try? activity.pruneCallsOlderThan(days: ActivityStore.retentionDays)
            self.activity = activity
            writerStatus = WriterStatus.load(from: source)
            let cloud = Self.makeMemoryCloud(source: source)
            self.memoryCloud = cloud
            self.memoryNotes = MemoryNoteStore(cloud: cloud, source: source)
            makeConfiguration = configuration
            window = try source.newestChatPage(Self.pageSize)
            hasOlder = try window.first.map { try !source.page(before: $0.id, limit: 1).isEmpty } ?? false
            isReady = true
            refreshWorkflows()
            await refreshAlerts()
            // Open at the first new Post from what this device already holds; Posts that sync in later do not move
            // a Chat that may already be being read.
            showFirstNewPost()
            let sourceChanges = source.changes()
            sourceListener = Task { [weak self] in
                for await entry in sourceChanges {
                    self?.insert(entry)
                    if let self {
                        await self.refreshAlerts()
                        #if os(macOS)
                            let shouldAlert = PostAlerts.macShouldAlert(for: entry, thisDevice: source.device)
                        #else
                            let shouldAlert = entry.kind == .post && entry.device == source.device
                        #endif
                        if shouldAlert, let all = try? source.entries(after: nil),
                           ChatTimeline(all).isUnacknowledgedPost(entry) {
                            await self.alertDelivery.show(entry)
                        }
                    }
                    if WorkflowTools.catalogKinds.contains(entry.kind) {
                        self?.refreshWorkflows()
                    }
                    if entry.kind == .forgotten {
                        // Forget here or on another device: show the redacted entries' new (empty) state.
                        self?.reloadForgotten(entry)
                    }
                    if entry.kind == .memoryUpdated {
                        if entry.device != source.device {
                            await self?.refreshLibrary()
                        } else {
                            self?.writerStatus = WriterStatus.load(from: source)
                            self?.notesRevision += 1
                        }
                    }
                }
            }
            let activityChanges = activity.changes()
            activityListener = Task { [weak self] in
                for await _ in activityChanges { self?.activityRevision += 1 }
            }
            #if ZWEI_CLOUDKIT
                if source.url != nil {
                    let sync = SourceSync(
                        source: source, engineFactory: CloudKitSyncEngine.factory(),
                        phonePushEnabled: PostAlerts.phonePushEnabled(for:),
                        suppressMacAlert: PostAlerts.shouldSuppressMacAlert(for:))
                    self.sync = sync
                    try? await sync.start()
                    try? await sync.syncNow()
                    let activitySync = ActivitySync(
                        activity: activity,
                        engineFactory: CloudKitSyncEngine.factory(recordType: ActivitySyncSchema.callRecordType)
                    )
                    self.activitySync = activitySync
                    try? await activitySync.start()
                }
            #endif
            alertDelegate.onTap = { [weak self] id in
                Task { @MainActor in
                    #if os(macOS)
                        NSApp.activate()
                        NotificationCenter.default.post(name: PostAlerts.openMainWindow, object: nil)
                    #endif
                    try? await self?.sync?.fetchChanges()
                    self?.jump(to: id)
                }
            }
            await alertDelivery.start(alertDelegate)
            if let link = pendingLink {
                pendingLink = nil
                await show(link)
            }
            #if os(macOS) && ZWEI_CLOUDKIT
                // The Mac has no CloudKit push, so its sync engine fetches only when asked. While the Mac is in use the
                // iPhone leaves its Posts' Alerts to it: fetch them here so the source listener can show them.
                macPresenceLoop = Task { [weak self] in
                    while !Task.isCancelled {
                        if await PostAlerts.publishMacActivity() { try? await self?.sync?.fetchChanges() }
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
            #endif
            await backfillSyncedClientIDs()
            await refreshGoogleConnectionStatus()
            isXConnected = (try? await KeychainXTokenStore().load()) != nil
            isGitHubConnected = (try? await KeychainGitHubTokenStore().load()) != nil
            refreshRemindersAccess()
            await openEngine()
        } catch {
            lastError = "Zwei could not start: \(error)"
        }
    }

    private func refreshAlerts() async {
        guard let source, let entries = try? source.entries(after: nil) else { return }
        let timeline = ChatTimeline(entries)
        let proposals = openProposals(in: timeline)
        let posts = timeline.needsYouPosts
        needsYouCount = posts.count + proposals.count
        let newPostEntries = timeline.newPosts
        newPosts = newPostEntries.first.map { NewPosts(firstID: $0.id, count: newPostEntries.count) }
        newPostIDs = Set(newPostEntries.map(\.id))
        #if os(macOS)
            menuNeedsYou = MenuBarProjection.NeedsYou(posts: posts, openProposals: proposals)
            latestRunPosts = MenuBarProjection.RunPost.latestByWorkflow(in: timeline)
        #endif
        await alertDelivery.update(entries, needsYouCount)
    }

    /// Opens the runner on the saved Gemini key, if there is one and it is not open yet.
    private func openEngine() async {
        guard engine == nil, let source, let makeConfiguration else { return }
        guard let key = try? await geminiKeyStore.load() else {
            hasGeminiKey = false
            return
        }
        hasGeminiKey = true
        do {
            var configuration = makeConfiguration(source, key)
            if configuration.notes is EmptyNoteStore, let memoryNotes {
                configuration.notes = memoryNotes
            }
            configuration.connections = TurnRunner.ConnectionStatus(
                gmailConnected: isGmailConnected, xConnected: isXConnected)
            if configuration.activity == nil {
                configuration.activity = activity
            }
            if configuration.monthlyBudgetUSD == nil {
                configuration.monthlyBudgetUSD = { AppModel.monthlyBudgetUSD }
            }
            if configuration.proposalCloud == nil {
                configuration.proposalCloud = memoryCloud
            }
            configuration.workingContext = AppModel.workingContextPolicy
            var writer: MemoryWriter?
            if let memoryNotes, let memoryCloud {
                writer = MemoryWriter(
                    MemoryWriter.Configuration(
                        source: source,
                        notes: memoryNotes,
                        cloud: memoryCloud,
                        providers: configuration.providers,
                        activity: activity,
                        monthlyBudgetUSD: { AppModel.monthlyBudgetUSD },
                        corePlacement: { AppModel.savedCorePlacement }
                    )
                )
            }
            if let writer {
                // Compaction drops only what the Writer has passed, and the Writer runs just before it (§2.4, §3.9).
                configuration.tools.append(writer.coreUpdateTool())
                configuration.writerCursor = { await writer.cursor() }
                configuration.prepareForCompaction = { _ = await writer.runNow(reason: .beforeCompaction) }
            }
            let engine = try await TurnRunner.open(configuration)
            self.engine = engine
            missingSetup = engine.missingSetup
            if let writer {
                self.memoryWriter = writer
                await writer.startMonitoring()
                writerStatus = await writer.status
            }
            startWorkflowRunner(configuration: configuration)
            let events = await engine.events()
            listener = Task { [weak self] in
                for await event in events { self?.apply(event) }
            }
        } catch {
            lastError = "Zwei could not start the Chat: \(error)"
        }
    }

    // MARK: Workflows

    #if os(macOS)
        func menuWorkflowActivity(at now: Date) -> MenuBarProjection.WorkflowActivity? {
            MenuBarProjection.workflowActivity(
                workflows: workflows, runs: workflowRuns, latestRunPosts: latestRunPosts, now: now
            ) { failurePost in
                // A later Run may have made no Post. Activity still records its Calls;
                // Watch polls have their own reference and don't count as Runs.
                _ = activityRevision
                let workflowIDs = Set(workflows.map(\.id))
                let calls = (try? activity?.calls(startingAfter: failurePost.writtenAt)) ?? []
                return calls.contains { call in
                    guard let runID = call.reference?.runID, let workflowID = call.source.workflowID else {
                        return false
                    }
                    return runID != (failurePost.post?.runID ?? failurePost.id.description)
                        && workflowIDs.contains(workflowID)
                }
            }
        }

        func refreshLoginItemStatus() {
            guard source != nil else { return }
            loginItemStatus = MainAppLoginItem().status
        }

        func showChat() {
            openChatRequest = UUID()
        }
    #endif

    /// Re-folds the Workflows from Source and keeps the Mac's login item in step: registered with the first
    /// Workflow, unregistered when none are left.
    private func refreshWorkflows() {
        guard let source, let catalog = try? WorkflowTools.catalog(source) else { return }
        workflowCatalog = catalog
        workflows = catalog.workflows
        #if os(macOS)
            loginItemStatus =
                (try? LoginItemReconciler.reconcile(MainAppLoginItem(), workflowCount: workflows.count))
                ?? MainAppLoginItem().status
        #endif
    }

    func isWorkflowDraftConfirmed(_ draftID: EntryID) -> Bool {
        workflowCatalog.isConfirmed(draftID)
    }

    /// Confirms a Workflow draft card from the Chat.
    func confirmWorkflowDraft(_ draftID: EntryID) {
        guard let source else { return }
        do {
            try WorkflowTools.confirmDraft(draftID, in: source)
        } catch {
            lastError = "Zwei could not confirm the Workflow: \(error.localizedDescription)"
        }
    }

    func setWorkflowPaused(_ paused: Bool, id: String) {
        guard let source else { return }
        do {
            try WorkflowManagement.setPaused(paused, id: id, in: source)
            refreshWorkflows()
            bookWorkflowBackgroundTask()
        } catch { lastError = error.localizedDescription }
    }

    @discardableResult
    func saveWorkflow(_ workflow: Workflow, previewedWatch: WatchSpec? = nil) -> Bool {
        guard let source else { return false }
        do {
            guard try WorkflowTools.catalog(source).workflow(id: workflow.id) != nil else {
                throw WorkflowManagement.Failure.missingWorkflow
            }
            try WorkflowManagement.save(workflow, in: source, previewedWatch: previewedWatch)
            refreshWorkflows()
            bookWorkflowBackgroundTask()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func deleteWorkflow(id: String) {
        guard let source else { return }
        do {
            try WorkflowManagement.delete(id: id, in: source)
            refreshWorkflows()
            bookWorkflowBackgroundTask()
        } catch { lastError = error.localizedDescription }
    }

    func recentWorkflowRuns(id: String) -> [WorkflowManagement.RecentRun] {
        guard let source else { return [] }
        return (try? WorkflowManagement.recentRuns(id: id, in: source, activity: activity)) ?? []
    }

    /// Preview only: no Watch cursor or handled Item version changes until a Run completes.
    func previewWatch(_ watch: WatchSpec, workflowID: String) async throws -> [ItemDraft] {
        let startedAt = Date()
        let start = ContinuousClock.now
        var outcome: CallOutcome = .succeeded
        defer {
            if let activity {
                let elapsed = start.duration(to: .now).components
                let latency = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
                _ = try? activity.record(ActivityCall(startedAt: startedAt, device: activity.device,
                    kind: .connector(service: watch.service, operation: "watch_preview"),
                    source: .watch(workflowID: workflowID,
                        workflowName: workflows.first { $0.id == workflowID }?.name ?? "Watch preview"),
                    reference: .watch(workflowID), latencyMs: latency, outcome: outcome))
            }
        }
        do {
            return try await makeWatchPoller(github: LiveGitHubClient())
                .preview(watch)
        } catch {
            outcome = .failed(reason: "preview_failed")
            throw error
        }
    }

    /// On the Mac, runs due Workflows every minute while the app is open (in the menu bar, window closed or not),
    /// in this process beside the Chat's runner (§5.7). The iPhone only catches up: overdue Runs run when you open
    /// the app and from its `BGProcessingTask` (§5.12); claims keep either from posting twice.
    private func startWorkflowRunner(configuration: TurnRunner.Configuration) {
        guard workflowRunner == nil, let source, let memoryCloud else { return }
        var runnerConfiguration = Self.workflowRunnerConfiguration(
            source: source, notes: configuration.notes, cloud: memoryCloud, activity: activity,
            chat: configuration, watchPoller: makeWatchPoller(github: LiveGitHubClient()))
        runnerConfiguration.onRunActivity = { [weak self] activity in
            await self?.applyWorkflowRunActivity(activity)
        }
        let runner = WorkflowRunner(runnerConfiguration)
        workflowRunner = runner
        #if os(macOS)
            workflowLoop = Task {
                var lastPoll = Date.distantPast
                while !Task.isCancelled {
                    await runner.runDue()
                    if Date().timeIntervalSince(lastPoll) >= 300 {
                        await runner.pollWatches()
                        lastPoll = Date()
                    }
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        #else
            catchUpWorkflows(checkWatches: true)
        #endif
    }

    /// How long a Run that ended without a Post stays on screen saying so.
    nonisolated static let workflowRunNoticeDuration: Duration = .seconds(8)

    /// Shows a Run as running while it runs; one that ends with a Post disappears (the Post shows instead), one that
    /// ends quiet or failed says so briefly.
    func applyWorkflowRunActivity(_ activity: WorkflowRunActivity) {
        switch activity {
        case .started(let id, let name):
            let status = WorkflowRunStatus(id: id, name: name, phase: .running)
            if let index = workflowRuns.firstIndex(where: { $0.id == id }) {
                workflowRuns[index] = status
            } else {
                workflowRuns.append(status)
            }
        case .ended(let id, let ending):
            guard let index = workflowRuns.firstIndex(where: { $0.id == id }) else { return }
            switch ending {
            case .posted:
                workflowRuns.remove(at: index)
            case .quiet, .failed:
                let phase: WorkflowRunStatus.Phase = ending == .quiet ? .quiet : .failed
                workflowRuns[index].phase = phase
                Task { [weak self] in
                    try? await Task.sleep(for: Self.workflowRunNoticeDuration)
                    self?.workflowRuns.removeAll { $0.id == id && $0.phase == phase }
                }
            }
        }
    }

    /// The iPhone: runs overdue Workflow Runs now (on opening the app) and books the background task for the next
    /// due time.
    func catchUpWorkflows(checkWatches: Bool = false) {
        #if os(iOS)
            guard let runner = workflowRunner, workflowLoop == nil else { return }
            workflowLoop = Task { [weak self] in
                await runner.runDue()
                if checkWatches { await runner.pollWatches() }
                BackgroundProcessingTask.workflows.schedule(notBefore: runner.nextDueTime(after: Date()))
                self?.workflowLoop = nil
            }
        #endif
    }

    /// The iPhone: books the Workflows' `BGProcessingTask` for the next due time (cancelled when none is left).
    func bookWorkflowBackgroundTask() {
        #if os(iOS)
            guard let runner = workflowRunner else { return }
            BackgroundProcessingTask.workflows.schedule(notBefore: runner.nextDueTime(after: Date()))
        #endif
    }

    /// How long a Run must be overdue before the iPhone runs it, leaving the Mac its first go (§5.12).
    nonisolated static let iPhoneOverdueAfter: TimeInterval = 5 * 60

    nonisolated static func workflowRunnerConfiguration(
        source: SourceStore, notes: any NoteStore, cloud: any MemoryCloudDatabase, activity: ActivityStore?,
        chat: TurnRunner.Configuration, watchPoller: WatchPoller? = nil
    ) -> WorkflowRunner.Configuration {
        #if os(macOS)
            let overdueAfter: TimeInterval = 0
            let watchDevice = WorkflowRunner.WatchDevice.mac
        #else
            let overdueAfter = iPhoneOverdueAfter
            let watchDevice = WorkflowRunner.WatchDevice.iPhone
        #endif
        return WorkflowRunner.Configuration(
            source: source, notes: notes, cloud: cloud, providers: chat.providers, tools: chat.tools,
            writeRegistry: chat.writeRegistry, activity: activity, overdueAfter: overdueAfter, watchPoller: watchPoller,
            watchDevice: watchDevice)
    }

    /// The Mac's "Wake Mac for Workflows" guide (§5.8) for the Workflows in force.
    var wakeMacGuide: WakeMacGuide { WakeMacGuide(workflows: workflows) }

    /// The `pmset` command you said you ran, kept per device.
    private(set) var appliedWakeCommand: String? = UserDefaults.standard.string(forKey: AppModel.appliedWakeCommandKey)

    /// Records that you ran the guide's command (or, with nil, cancelled it).
    func markWakeCommandApplied(_ command: String?) {
        appliedWakeCommand = command
        UserDefaults.standard.set(command, forKey: Self.appliedWakeCommandKey)
    }

    nonisolated static let appliedWakeCommandKey = "appliedWakeCommand"

    func apply(_ event: TurnEvent) {
        switch event {
        case .entryAdded(let entry):
            insert(entry)
        case .replyStarted(let reply):
            inFlight = reply
            activeToolName = nil
        case .replyDelta(let message, let delta):
            if inFlight?.message == message { inFlight?.text += delta }
        case .replyRewritten(let message, let text):
            if inFlight?.message == message { inFlight?.text = text }
        case .replyEnded(let message):
            if inFlight?.message == message {
                inFlight = nil
                activeToolName = nil
            }
        case .setupStatusChanged(let gaps):
            missingSetup = gaps
        case .toolCalled(let turn, let name):
            if inFlight?.message == turn { activeToolName = name }
        }
    }

    /// Puts a new entry in its place in the window. Entries outside the current window are left for paging, except
    /// Reactions targeting an entry currently in the window so they fold immediately.
    private func insert(_ entry: SourceEntry) {
        guard !window.contains(where: { $0.id == entry.id }) else { return }
        let targetsVisible = (entry.kind == .reaction
            || entry.kind == .proposalConfirm
            || entry.kind == .proposalCancel
            || entry.kind == .writeUndo)
            && entry.target.map { target in window.contains(where: { $0.id == target }) } == true
        if !targetsVisible {
            if let first = window.first, hasOlder, SourceEntry.ordered(entry, before: first) { return }
            if let last = window.last, hasNewer, SourceEntry.ordered(last, before: entry) { return }
        }
        let index = window.lastIndex { SourceEntry.ordered($0, before: entry) }.map { $0 + 1 } ?? 0
        window.insert(entry, at: index)
    }

    /// Fetches the previous page off the UI actor as the Chat approaches the top.
    func loadOlder() async {
        guard hasOlder, let source, let first = window.first else { return }
        let jump = jumpRequest
        let limit = Self.pageSize
        while !Task.isCancelled, window.first?.id == first.id, jumpRequest == jump {
            let revision = source.reorderCount
            do {
                let (entries, more) = try await Task.detached(priority: .userInitiated) {
                    let page = try source.chatPage(before: first.id, limit: limit)
                    let reactions = try source.reactions(targeting: page.map(\.id))
                    let more = try page.first.map { try !source.page(before: $0.id, limit: 1).isEmpty } ?? false
                    return (page + reactions, more)
                }.value
                guard !Task.isCancelled, window.first?.id == first.id, jumpRequest == jump else { return }
                // A late sync or Forget may have changed what belongs in the page while it was being read.
                guard source.reorderCount == revision else { continue }
                var existingIDs = Set(window.map(\.id))
                window = (window + entries.filter { existingIDs.insert($0.id).inserted })
                    .sorted(by: SourceEntry.ordered(_:before:))
                hasOlder = more
            } catch {
                guard !Task.isCancelled, window.first?.id == first.id, jumpRequest == jump else { return }
                lastError = "Could not load older messages: \(error)"
            }
            return
        }
    }

    /// Loads the page of Source after the window when viewing a historical jump window.
    func loadNewer() {
        guard hasNewer, let source, let last = window.last else { return }
        do {
            let page = try source.page(after: last.id, limit: Self.pageSize)
            let reactions = try source.reactions(targeting: page.map(\.id))
            let existingIDs = Set(window.map(\.id))
            let additions = (page + reactions).filter { !existingIDs.contains($0.id) }
            window.append(contentsOf: additions)
            window.sort(by: SourceEntry.ordered(_:before:))
            let more = try page.last.map { try !source.page(after: $0.id, limit: 1).isEmpty } ?? false
            hasNewer = page.count == Self.pageSize && more
        } catch {
            lastError = "Could not load newer messages: \(error)"
        }
    }

    /// Jumps the Chat to `target`, loading a window around it.
    func jump(to target: EntryID, style: JumpRequest.Style = .entry) {
        guard let source else { return }
        do {
            let loaded = try source.window(around: target, before: 50, after: 50)
            guard !loaded.entries.isEmpty else { return }
            window = loaded.entries
            hasOlder = loaded.hasOlder
            hasNewer = loaded.hasNewer
            jumpRequest = JumpRequest(entryID: target, style: style)
            if style == .entry { jumpedSinceLeft = true }
        } catch {
            lastError = "Could not jump to message: \(error)"
        }
    }

    /// Moves the Chat to the first new Post, if there is one, keeping the newest page when it already holds it.
    private func showFirstNewPost() {
        guard let target = newPosts?.firstID else { return }
        if !hasNewer, window.contains(where: { $0.id == target }) {
            jumpRequest = JumpRequest(entryID: target, style: .firstNewPost)
        } else {
            jump(to: target, style: .firstNewPost)
        }
    }

    /// Zwei went to the background (iPhone) or another app came to the front (Mac).
    func leftFront() {
        guard !isAway else { return }
        isAway = true
        newPostIDsWhenLeft = newPostIDs
        jumpedSinceLeft = false
    }

    /// Zwei came back to the front: reopen at the first new Post only if a Post arrived while it was away, and not
    /// over an explicit jump (an Alert tap) made meanwhile.
    func returnedToFront() async {
        guard isAway else { return }
        isAway = false
        let idsWhenLeft = newPostIDsWhenLeft
        try? await sync?.fetchChanges()
        await refreshAlerts()
        guard !isAway, !jumpedSinceLeft, !newPostIDs.subtracting(idsWhenLeft).isEmpty else { return }
        showFirstNewPost()
    }

    /// Opens a `zwei://` link, such as a Reminder's link back to the Chat: shows that Source entry in the Chat,
    /// loading the window around it if it is outside the one loaded. Other `zwei://` routes (X's OAuth callback,
    /// which its sign-in session takes) are left alone.
    func open(_ url: URL) {
        guard let link = ZweiLink(url: url) else { return }
        guard isReady else {
            pendingLink = link
            return
        }
        Task { await show(link) }
    }

    private func show(_ link: ZweiLink) async {
        guard let source else { return }
        switch link {
        case .entry(let id):
            // The entry may have been written on the other device and not have arrived yet.
            if (try? source.entry(id)) == nil { try? await sync?.fetchChanges() }
            guard let entry = try? source.entry(id), !entry.isForgotten else {
                lastError = "That message is not in the Chat on this device (it may have been forgotten)."
                return
            }
            // An Item shows folded onto its tool call, so the tool call is where to scroll.
            let target = entry.kind == .item ? (entry.target ?? id) : id
            jump(to: target)
        }
    }

    /// Returns the Chat to the newest page of Source.
    func jumpToLatest() {
        guard let source else { return }
        do {
            let latest = try source.newestChatPage(Self.pageSize)
            window = latest
            hasOlder = try window.first.map { try !source.page(before: $0.id, limit: 1).isEmpty } ?? false
            hasNewer = false
            jumpRequest = nil
        } catch {
            lastError = "Could not return to latest messages: \(error)"
        }
    }

    /// Appends an emoji Reaction pointing at `target`. Syncs through SourceSync and folds onto `target`.
    func react(_ emoji: String, to target: EntryID) {
        guard let source else { return }
        let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try source.append(.reaction(trimmed, targeting: target))
        } catch {
            lastError = "Could not save reaction: \(error)"
        }
    }

    /// Runs the palette query against Source.
    func searchPalette(_ raw: String) -> (query: PaletteQuery, results: [PaletteResult]) {
        let query = PaletteQuery.parse(raw)
        guard let source, !query.isEmpty else { return (query, []) }
        let results = (try? source.searchPalette(query)) ?? []
        return (query, results)
    }

    /// Distinct Workflow names in Source, for palette `from:"..."` suggestions.
    func knownWorkflowNames() -> [String] {
        (try? source?.knownWorkflowNames()) ?? []
    }

    /// The Chat as shown: the window folded and grouped by day.
    var timeline: ChatTimeline {
        let entries = window
        if let cachedTimeline { return cachedTimeline }
        let timeline = ChatTimeline(entries)
        cachedTimeline = timeline
        return timeline
    }

    /// Loads the stored full text for an Item version from Source (for expanding a tool card).
    func itemContent(for versionID: ItemVersionID) -> ItemContent? {
        try? source?.itemContent(for: versionID)
    }

    // MARK: Spend & Activity

    /// Saves the monthly Budget in USD (empty or non-positive clears it).
    func updateMonthlyBudget(_ text: String) {
        monthlyBudgetText = text
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "$", with: "")
        if let value = Double(cleaned), value > 0 {
            UserDefaults.standard.set(value, forKey: Self.monthlyBudgetUSDKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.monthlyBudgetUSDKey)
        }
        activityRevision += 1
    }

    func currentMonthSpendSummary(at date: Date = Date()) -> SpendSummary {
        let month = YearMonth.from(date)
        let budget = Self.monthlyBudgetUSD
        if let summary = try? activity?.spendSummary(for: month, budgetUSD: budget) {
            return summary
        }
        return SpendSummary(
            month: month, budgetUSD: budget, totalEstimatedUSD: 0, byCategory: [:], byBrain: [:],
            routingEstimatedUSD: 0)
    }

    func activityCalls(matching filter: ActivityFilter = ActivityFilter(), limit: Int = 200) -> [ActivityCall] {
        (try? activity?.calls(matching: filter, limit: limit)) ?? []
    }

    func calls(forTurn turnID: EntryID) -> [ActivityCall] {
        (try? activity?.calls(forTurn: turnID)) ?? []
    }

    func monthlyBrainTotals() -> [MonthlyBrainTotal] {
        (try? activity?.monthlyTotals()) ?? []
    }

    func availableWorkflowsInActivity() -> [(id: String, name: String)] {
        let calls = (try? activity?.calls(limit: 500)) ?? []
        var seen: [String: String] = [:]
        for call in calls {
            if let id = call.source.workflowID, let name = call.source.workflowName, seen[id] == nil {
                seen[id] = name
            }
        }
        return seen.map { (id: $0.key, name: $0.value) }.sorted { $0.name < $1.name }
    }

    /// Whether this device's Turn is running.
    var isReplying: Bool { inFlight != nil }

    /// Whether the Chat can send: the runner is open.
    var canSend: Bool { engine != nil }

    // MARK: Private

    /// The model on this device that runs Private Turns (`nil` in tests and previews without one).
    private let localModel: (any LocalModelRuntime)?
    /// Downloads, verifies and deletes this device's Private weights (`nil` in tests and previews, which inject one).
    private let localModelManager: LocalModelManager?
    /// Where this device's Private weights are, shown in Settings' Local model row.
    private(set) var localModelState: LocalModelState
    /// The space the last Delete freed, shown in the Local model row until the next download.
    private(set) var localModelFreedBytes: Int64?
    /// The model this device downloads, for the Local model row.
    var localModelRepository: LocalModelRepository { localModelManager?.repository ?? .private }
    /// This device's Private toggle: per device (UserDefaults, never synced), kept across launches, on until turned
    /// off. While on, every send runs on the Private Brain without Routing.
    private(set) var isPrivateOn: Bool
    /// Incremented each time Private is switched on, so the Chat shows its one-line note again.
    private(set) var privateSwitchedOnCount = 0
    static let privateOnKey = "privateBrainOn"
    /// The line shown each time Private is switched on.
    static let privateNote = "Replies run on this device; memory still uses Gemini."

    /// Whether the toggle can be switched on: this device has a runtime and its weights are downloaded and verified
    /// (in memory or not; after a failed load too, so the next send can try again).
    var isLocalModelAvailable: Bool { localModel != nil && localModelState.isModelAvailable }

    /// Private is on and the model is being read into memory: the Chat shows "warming up". Sends meanwhile wait for
    /// the load.
    var isPrivateWarmingUp: Bool {
        guard isPrivateActive, case .loading = localModelState else { return false }
        return true
    }

    /// Starts (or, after a failure, resumes) downloading this device's Private model.
    func downloadLocalModel() {
        guard let localModelManager else { return }
        localModelFreedBytes = nil
        Task { await localModelManager.download() }
    }

    /// Stops the download in progress and discards it.
    func cancelLocalModelDownload() {
        guard let localModelManager else { return }
        Task { await localModelManager.cancel() }
    }

    /// Deletes this device's Private model, switching Private off, and notes the space freed.
    func deleteLocalModel() {
        guard let localModelManager else { return }
        if isPrivateOn { setPrivate(false) }
        Task { localModelFreedBytes = await localModelManager.delete() }
    }

    /// Private is on and can run: what the next send will use.
    var isPrivateActive: Bool { isPrivateOn && isLocalModelAvailable }

    func setPrivate(_ on: Bool) {
        guard !on || isLocalModelAvailable else { return }
        isPrivateOn = on
        UserDefaults.standard.set(on, forKey: Self.privateOnKey)
        if on { privateSwitchedOnCount += 1 }
        // The model is in memory only while Private is in use: load it now, free it now.
        if on {
            localModelManager?.warmUp()
        } else if let localModelManager {
            Task { await localModelManager.unload() }
        }
    }

    /// Zwei went to the background: the iPhone frees the Private model's memory so iOS doesn't end Zwei for it (the
    /// next Private send reloads it); the Mac keeps it until its idle unload.
    func enteredBackground() {
        guard let localModelManager else { return }
        Task { await localModelManager.enteredBackground() }
    }

    // MARK: Intents

    func searchWeb(_ text: String, brain: Brain) async throws -> GeminiSearch.Answer {
        guard let key = try await geminiKeyStore.load() else { throw GeminiSearch.Failure.missingKey }
        return try await GeminiSearch.ask(text, brain: brain, apiKey: key)
    }

    func send(_ text: String, force: Brain? = nil, usePrivate: Bool? = nil) {
        if hasNewer { jumpToLatest() }
        let privately = usePrivate ?? isPrivateActive
        Task {
            await perform { engine in
                if privately { try await engine.sendPrivately(text) } else { try await engine.send(text, force: force) }
            }
        }
    }

    func stop() {
        Task { await perform { try await $0.stop() } }
    }

    func retryableReply(in timeline: ChatTimeline) -> SourceEntry? {
        guard let device = source?.device, canSend, !isReplying, !hasNewer,
            let reply = timeline.entries.last(where: { $0.kind == .reply && $0.device == device }),
            reply.status?.isRetryable == true
        else { return nil }
        let message = timeline.entries.last { $0.kind == .message && $0.device == device }
        if let message, reply.target != message.id { return nil }
        return reply
    }

    /// Also recognizes interrupted replies made by older builds that didn't save the Brain.
    func wasPrivate(_ reply: SourceEntry) -> Bool {
        if reply.turn?.origin == .private || reply.author?.provider == Brain.localProvider { return true }
        if case .failed(.localModelUnavailable) = reply.status { return true }
        return reply.author == nil && reply.status == .failed(.interrupted) && isPrivateOn
    }

    func canRetryOnOriginalBrain(_ reply: SourceEntry, usePrivate: Bool? = nil) -> Bool {
        let privately = wasPrivate(reply) || (usePrivate ?? isPrivateActive)
        return !privately || isLocalModelAvailable
    }

    /// Answers the failed message again, keeping Private replies on-device.
    func retry(_ reply: SourceEntry, usePrivate: Bool? = nil) {
        let privately = wasPrivate(reply) || (usePrivate ?? isPrivateActive)
        guard !privately || isLocalModelAvailable else { return }
        Task {
            await perform {
                if privately { try await $0.retryPrivately(replyID: reply.id) }
                else { try await $0.retry(replyID: reply.id) }
            }
        }
    }

    /// "Send with Gemini" on a failed Private reply: retries that one Turn as an ordinary routed Turn. Private stays on.
    func sendWithGemini(_ reply: SourceEntry) {
        Task { await perform { try await $0.sendWithGemini(replyID: reply.id) } }
    }

    func confirmProposal(_ proposalID: EntryID) {
        Task {
            let outcome = await perform { try await $0.confirmProposal(proposalID) }
            switch outcome {
            case .alreadyClaimed(let device):
                proposalsClaimedElsewhere[proposalID] = .confirmed(by: device, at: Date())
            case .completedElsewhere(let device):
                proposalsClaimedElsewhere[proposalID] = .completedElsewhere(by: device)
            default:
                break
            }
            await refreshAlerts()
        }
    }

    /// A Proposal's state in the Chat: from Source, or confirmed elsewhere when another device won the claim.
    func proposalState(_ proposalID: EntryID, in timeline: ChatTimeline) -> ProposalState {
        let state = timeline.proposalState(for: proposalID)
        if state.isOpen, let claimed = proposalsClaimedElsewhere[proposalID] {
            return claimed
        }
        return state
    }

    /// Open Proposal cards shown by the Chat's Needs you tray.
    func openProposals(in timeline: ChatTimeline) -> [SourceEntry] {
        timeline.openProposals.filter { proposalState($0.id, in: timeline).isOpen }
    }

    func cancelProposal(_ proposalID: EntryID) {
        Task { await perform { try await $0.cancelProposal(proposalID) } }
    }

    func retryProposal(_ proposalID: EntryID) {
        Task { _ = await perform { try await $0.retryProposal(proposalID) } }
    }

    func undoWrite(writeID: UUID, in resultEntryID: EntryID) {
        Task { await perform { try await $0.undoWrite(writeID: writeID, in: resultEntryID) } }
    }

    // MARK: Gemini key

    /// Saves the Gemini key to the Keychain (an empty one removes it) and opens the runner if it can now.
    func setGeminiKey(_ key: String) async {
        do {
            try await geminiKeyStore.save(key)
            hasGeminiKey = (try await geminiKeyStore.load()) != nil
            if hasGeminiKey {
                await openEngine()
            } else if let engine {
                // The runner keeps the key it opened with; closing it means no Turn runs without a key.
                await memoryWriter?.stopMonitoring()
                memoryWriter = nil
                try? await engine.close()
                self.engine = nil
                listener?.cancel()
                inFlight = nil
            }
        } catch {
            lastError = "Could not save the Gemini key: \(error.localizedDescription)"
        }
    }

    // MARK: Working context

    /// Saves "Memory in prompt". Takes effect from the next Turn and the next Writer run.
    func updateCorePlacement(_ placement: CorePlacement) {
        corePlacement = placement
        UserDefaults.standard.set(placement.rawValue, forKey: Self.corePlacementKey)
    }

    /// Saves the cache-idle threshold in minutes (at least 1). Takes effect from the next Turn.
    func updateCacheIdleMinutes(_ minutes: Int) {
        let clamped = max(1, minutes)
        cacheIdleMinutes = clamped
        UserDefaults.standard.set(clamped, forKey: Self.cacheIdleMinutesKey)
    }

    // MARK: Connections

    /// Saves the maximum number of X posts read per user request. Takes effect immediately.
    func updateXPostsReadCap(_ cap: Int) {
        let clamped = max(1, cap)
        xPostsReadCap = clamped
        UserDefaults.standard.set(clamped, forKey: Self.xPostsReadCapKey)
    }

    /// Saves the Google OAuth Client ID (public native-app identifier; not a secret).
    func updateGmailClientID(_ id: String) {
        gmailClientIDText = id
        UserDefaults.standard.set(id, forKey: Self.gmailClientIDKey)
    }

    /// Saves the X OAuth 2.0 Client ID (public native-app identifier; not a secret).
    func updateXClientID(_ id: String) {
        xClientIDText = id
        UserDefaults.standard.set(id, forKey: Self.xClientIDKey)
    }

    /// Checks whether X tokens are currently stored in the Keychain.
    func refreshXConnectionStatus() async {
        isXConnected = (try? await KeychainXTokenStore().load()) != nil
        await syncConnectionStatusToEngine()
    }

    private func syncConnectionStatusToEngine() async {
        guard let engine else { return }
        await engine.updateConnections(
            TurnRunner.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
        missingSetup = engine.missingSetup
    }

    /// Connects X using OAuth 2.0 with PKCE and read-only scopes; stores tokens only in the Keychain.
    func connectX(clientID: String) async {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Enter your X OAuth 2.0 client ID before connecting."
            return
        }
        xClientIDText = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.xClientIDKey)
        let oauth = XOAuth(
            configuration: XOAuthConfiguration(clientID: trimmed, redirectURI: Self.xRedirectURI),
            tokenStore: KeychainXTokenStore()
        )
        let request = oauth.beginAuthorization()
        do {
            let callbackURL = try await webAuthSession.authenticate(
                url: request.authorizationURL,
                callbackScheme: Self.xRedirectURI.scheme ?? "zwei"
            )
            try await oauth.completeAuthorization(callbackURL: callbackURL, request: request)
            isXConnected = true
            await syncConnectionStatusToEngine()
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // User dismissed the browser sheet; not an error.
        } catch is CancellationError {
            // Cancelled.
        } catch {
            lastError = "Could not connect X: \(error)"
        }
    }

    /// Disconnects X and removes its tokens from the Keychain.
    func disconnectX() async {
        do {
            try await Self.xOAuth.disconnect()
            isXConnected = false
            await syncConnectionStatusToEngine()
        } catch {
            lastError = "Could not disconnect X: \(error)"
        }
    }

    /// Backfills the local OAuth client ID into existing iCloud-synced Keychain tokens created before client IDs were
    /// stored alongside tokens, so companion devices can refresh without re-entering them in Settings.
    private func backfillSyncedClientIDs() async {
        let localXClientID = xClientIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localXClientID.isEmpty {
            let xStore = KeychainXTokenStore()
            if var tokens = try? await xStore.load(), tokens.clientID == nil {
                tokens.clientID = localXClientID
                try? await xStore.save(tokens)
            }
        }
        let localGmailClientID = gmailClientIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localGmailClientID.isEmpty {
            let gmailStore = KeychainGmailTokenStore(service: "com.tejaskale.zwei.gmail", synchronizable: true)
            if var tokens = try? await gmailStore.load(), tokens.clientID == nil {
                tokens.clientID = localGmailClientID
                try? await gmailStore.save(tokens)
            }
        }
    }

    private func refreshGoogleConnectionStatus() async {
        await googleAccounts.resolveLegacyEmail()
        guard let connections = try? await googleAccounts.connections() else { return }
        googleConnections = connections
        isGmailConnected = connections.contains {
            $0.scopes.contains(GmailOAuth.gmailReadOnlyScope) || $0.scopes.contains(GmailOAuth.gmailModifyScope)
        }
        if gmailClientIDText.isEmpty, let clientID = connections.compactMap(\.clientID).first {
            updateGmailClientID(clientID)
        }
    }

    /// Connects Google (Gmail + Calendar) via OAuth 2.0 with PKCE using the parameterised default scopes.
    func connectGmail(clientID: String, replacing connection: GoogleAccounts.Connection? = nil) async {
        guard !isConnectingGmail else { return }
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = GmailError.missingClientID.localizedDescription
            return
        }
        isConnectingGmail = true
        defer { isConnectingGmail = false }
        do {
            gmailClientIDText = trimmed
            UserDefaults.standard.set(trimmed, forKey: Self.gmailClientIDKey)
            let config = GmailOAuthConfiguration(clientID: trimmed)
            let authRequest = GmailOAuth.makeAuthorizationRequest(
                configuration: config, chooseAccount: connection?.email == nil, loginHint: connection?.email)
            let callbackURL = try await webAuthSession.authenticate(
                url: authRequest.url, callbackScheme: config.callbackScheme)
            try await googleAccounts.connect(url: callbackURL, request: authRequest, configuration: config,
                                             replacing: connection)
            await refreshGoogleConnectionStatus()
            await syncConnectionStatusToEngine()
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // User dismissed the sign-in sheet; no alert needed.
        } catch is CancellationError {
            // Cancelled.
        } catch GmailError.authorizationCancelled {
            // User dismissed the sign-in sheet; no alert needed.
        } catch {
            lastError = error.localizedDescription
        }
    }

    func reconsentGoogle(_ connection: GoogleAccounts.Connection) async {
        await connectGmail(clientID: connection.clientID ?? gmailClientIDText, replacing: connection)
    }

    /// Saves a GitHub Personal Access Token to the iCloud-synced Keychain, or removes it when empty.
    func setGitHubToken(_ token: String) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try await KeychainGitHubTokenStore().delete()
                isGitHubConnected = false
            } else {
                try await KeychainGitHubTokenStore().save(trimmed)
                isGitHubConnected = true
            }
        } catch {
            lastError = "Could not save GitHub token: \(error.localizedDescription)"
        }
    }

    /// Disconnects GitHub and removes its token from the Keychain.
    func disconnectGitHub() async {
        await setGitHubToken("")
    }

    /// Re-reads Reminders access, so a revoke in System Settings shows when Zwei comes back to the front.
    func refreshRemindersAccess() {
        remindersAccess = remindersClient.access
    }

    /// Connects Reminders: asks for full Reminders access (the system prompts only the first time), then makes the
    /// Zwei list in iCloud Reminders if it is missing.
    func connectReminders() async {
        isConnectingReminders = true
        defer { isConnectingReminders = false }
        do {
            remindersAccess = try await remindersClient.connect()
            guard remindersAccess == .connected else { return }
            let lists = try await remindersClient.lists()
            if let id = Self.savedRemindersZweiListID, let chosen = lists.first(where: { $0.id == id }) {
                updateRemindersZweiList(chosen)
            } else {
                let zweiList = try await remindersClient.ensureList(titled: Self.savedRemindersZweiListTitle)
                updateRemindersZweiList(zweiList)
            }
            await refreshRemindersLists()
        } catch {
            remindersAccess = remindersClient.access
            lastError = "Could not connect Reminders: \(error.localizedDescription)"
        }
    }

    /// Re-reads the lists the Zwei list picker offers: those Zwei may write to.
    func refreshRemindersLists() async {
        guard remindersAccess == .connected else {
            remindersLists = []
            return
        }
        remindersLists = ((try? await remindersClient.lists()) ?? []).filter(\.allowsModifications)
    }

    /// Saves the Zwei list: where Reminders go unless a message names another list. Takes effect at once.
    func updateRemindersZweiList(_ list: RemindersList) {
        remindersZweiListID = list.id
        UserDefaults.standard.set(list.id, forKey: Self.remindersZweiListIDKey)
        UserDefaults.standard.set(list.title, forKey: Self.remindersZweiListTitleKey)
    }

    /// Saves the default nudge time (minutes after midnight). Takes effect at once.
    func updateRemindersNudgeMinutes(_ minutes: Int) {
        let clamped = min(24 * 60 - 1, max(0, minutes))
        remindersNudgeMinutes = clamped
        UserDefaults.standard.set(clamped, forKey: Self.remindersNudgeMinutesKey)
    }

    /// Disconnects Reminders on this device. Zwei stops reading them; the system permission stays as it is.
    func disconnectReminders() {
        remindersClient.disconnect()
        remindersLists = []
        refreshRemindersAccess()
    }

    /// Disconnects Google (Gmail and Calendar) and removes its tokens from the Keychain.
    func disconnectGmail(_ connection: GoogleAccounts.Connection) async {
        do {
            try await googleAccounts.disconnect(connection.id)
            await refreshGoogleConnectionStatus()
            await syncConnectionStatusToEngine()
        } catch {
            lastError = error.localizedDescription
        }
    }


    private func perform<T>(_ intent: (TurnRunner) async throws -> T) async -> T? {
        guard let engine else {
            lastError = "Add your Gemini key in Settings to chat."
            return nil
        }
        do {
            return try await intent(engine)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    // MARK: Library

    /// Core, if it exists yet.
    func coreNote() -> TopicNote? {
        _ = notesRevision
        return try? memoryNotes?.core()
    }

    /// All Topic notes other than Core, most recently updated first.
    func topicNotes() -> [TopicNote] {
        _ = notesRevision
        return ((try? memoryNotes?.topicNotes()) ?? []).sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    /// Looks up a note (including Core) by id or title.
    func note(named name: String) -> TopicNote? {
        _ = notesRevision
        return try? memoryNotes?.note(named: name)
    }

    /// Rebuilds Links (the only derived view shown in the Library: `[[Note]]` links and backlinks).
    func noteLinks() -> LinksView {
        _ = notesRevision
        guard let memoryNotes else { return LinksView() }
        return (try? LinksView.rebuild(from: memoryNotes)) ?? LinksView()
    }

    /// Parses `note` into a ``NoteDocument`` with numbered citations, `✎` hand edits, `[[Note]]` links and backlinks.
    func noteDocument(for note: TopicNote, links: LinksView? = nil) -> NoteDocument {
        _ = notesRevision
        let resolvedLinks = links ?? noteLinks()
        let store = source
        return NoteDocument.parse(note: note, links: resolvedLinks) { entryID in
            try? store?.entry(entryID)
        }
    }

    /// Returns the id of a note citing `entryID`, if any (used by "Show in Library" from the Chat).
    func noteID(citing entryID: EntryID) -> String? {
        let links = noteLinks()
        guard let candidates = links.notesByCitation[entryID], !candidates.isEmpty else { return nil }
        return candidates.first(where: { $0 != TopicNote.coreID }) ?? candidates.first
    }

    /// Refreshes Topic notes, Core and Writer status from CloudKit.
    func refreshLibrary() async {
        if let memoryNotes {
            _ = try? await memoryNotes.refresh()
        }
        if let memoryWriter {
            writerStatus = await memoryWriter.status
        } else if let source {
            writerStatus = WriterStatus.load(from: source)
        }
        notesRevision += 1
    }

    /// Hand-edits one line of a Topic note or Core: appends a `.handEdit` Source entry ("Your edit") and replaces
    /// that line's citations with it.
    @discardableResult
    func editNoteLine(note: TopicNote, lineIndex: Int, newText: String) async throws -> HandEditResult {
        guard let source, let memoryNotes else {
            throw MemoryStoreError.invalidRecord(noteID: note.id)
        }
        let result = try await NoteHandEditor.editLine(
            in: note,
            lineIndex: lineIndex,
            newText: newText,
            source: source,
            notes: memoryNotes
        )
        notesRevision += 1
        return result
    }

    // MARK: Forget

    /// What forgetting `target` would do, for the preview sheet. `nil` (with ``lastError`` set) if it can't be
    /// worked out.
    func forgetPreview(for target: ForgetTarget) -> ForgetPreview? {
        guard let source, let memoryNotes else { return nil }
        do {
            return try Forget.preview(target, source: source, notes: memoryNotes)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Carries out a previewed Forget: redacts Source (syncing the marker), removes the lines from every note, and
    /// refreshes the Chat and Library. Can't be undone.
    func confirmForget(_ preview: ForgetPreview) async {
        guard let source, let memoryNotes else { return }
        do {
            try await Forget.confirm(preview, source: source, notes: memoryNotes)
            notesRevision += 1
            try? await sync?.sendChanges()
        } catch {
            lastError = "Forget did not finish: \(error.localizedDescription)"
        }
    }

    /// Replaces window entries a Forgotten marker redacted with their redacted versions.
    private func reloadForgotten(_ marker: SourceEntry) {
        guard let source, let ids = marker.forget.map({ Set($0.entryIDs) }) else { return }
        for index in window.indices where ids.contains(window[index].id) {
            if let redacted = try? source.entry(window[index].id) { window[index] = redacted }
        }
        notesRevision += 1
    }
}

extension AppModel {
    /// This device's Zwei file in Application Support: Source, its FTS5 index and the kit's working state. Never
    /// synced as a file (Source syncs entry by entry through CloudKit, #50).
    static func liveSource() throws -> SourceStore {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Zwei", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let store = try SourceStore.open(at: support.appendingPathComponent("Zwei.sqlite"), device: deviceID)
        _ = try? SourceSync.deleteLegacyLocalFilesOnce(in: support, store: store)
        return store
    }

    private func makeWatchPoller(github: any GitHubClient) -> WatchPoller {
        WatchPoller(github: github, googleAccounts: { [googleAccounts] in try await googleAccounts.connectorAccounts() })
    }

    /// The runner on Gemini, with the connector read and Write tools.
    func liveConfiguration(source: SourceStore, geminiKey: String) -> TurnRunner.Configuration {
        let xClient = LiveXClient(oauthProvider: { AppModel.xOAuth })
        let githubClient = LiveGitHubClient()
        let writeRegistry = WriteToolRegistry(
            gmail: gmailClient as? any GmailWriteClient,
            calendar: calendarClient as? any CalendarWriteClient,
            github: githubClient,
            x: xClient,
            reminders: remindersClient,
            remindersSettings: { AppModel.remindersWriteSettings },
            googleAccounts: { [googleAccounts] in try await googleAccounts.connectorAccounts() }
        )
        return TurnRunner.Configuration(
            source: source,
            providers: .gemini(apiKey: geminiKey),
            tools: [
                GeminiSearch.tool(apiKey: geminiKey),
                WebPageReader.tool(),
            ]
                + GoogleReadTools.make(gmail: gmailClient, calendar: calendarClient,
                                       accounts: { [googleAccounts] in try await googleAccounts.connectorAccounts() })
                + RemindersTools.tools(client: remindersClient)
                + XTools.make(
                    client: xClient,
                    postsReadCap: { AppModel.xPostsReadCap }
                )
                + GitHubTools.make(client: githubClient)
                + WorkflowTools.make(source: source, watchPoller: makeWatchPoller(github: githubClient)),
            writeRegistry: writeRegistry,
            proposalCloud: memoryCloud,
            localModel: localModel,
            urlFetcher: WebPageReader.liveFetcher)
    }

    /// This device's id on the Source entries it writes: made once and kept in UserDefaults, which is per device.
    static var deviceID: DeviceID {
        let key = "sourceDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key) { return DeviceID(saved) }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: key)
        return DeviceID(made)
    }

    static let docsURL = URL(string: "https://tejas-kale.github.io/Zwei/")!
    static let connectionsDocsURL = URL(string: "https://tejas-kale.github.io/Zwei/connections/")!
    static let geminiKeyURL = URL(string: "https://aistudio.google.com/apikey")!

    nonisolated static let xClientIDKey = "xClientID"
    nonisolated static let xPostsReadCapKey = "xPostsReadCap"
    nonisolated static let monthlyBudgetUSDKey = "monthlyBudgetUSD"
    nonisolated static let corePlacementKey = "corePlacement"
    nonisolated static let cacheIdleMinutesKey = "cacheIdleMinutes"

    /// "Memory in prompt" as set in Settings; B (Core in the "memory updated" entry) by default.
    nonisolated static var savedCorePlacement: CorePlacement {
        UserDefaults.standard.string(forKey: corePlacementKey).flatMap(CorePlacement.init(rawValue:)) ?? .default
    }

    /// The cache-idle threshold in minutes as set in Settings; 60 by default.
    nonisolated static var savedCacheIdleMinutes: Int {
        let saved = UserDefaults.standard.integer(forKey: cacheIdleMinutesKey)
        return saved > 0 ? saved : Int(WorkingContextPolicy.defaultCacheIdleThreshold / 60)
    }

    /// The working context policy, reading both settings at each Turn.
    nonisolated static var workingContextPolicy: WorkingContextPolicy {
        WorkingContextPolicy(
            cacheIdleThreshold: { TimeInterval(AppModel.savedCacheIdleMinutes * 60) },
            corePlacement: { AppModel.savedCorePlacement })
    }
    nonisolated static let xRedirectURI = URL(string: "zwei://oauth/x")!

    /// Monthly Budget in USD as entered in Settings → Spend, or `nil` if unset.
    nonisolated static var monthlyBudgetUSD: Double? {
        let saved = UserDefaults.standard.double(forKey: monthlyBudgetUSDKey)
        return saved > 0 ? saved : nil
    }

    private static func formatBudgetInput(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
    }

    nonisolated static let remindersZweiListIDKey = "remindersZweiListID"
    nonisolated static let remindersZweiListTitleKey = "remindersZweiListTitle"
    nonisolated static let remindersNudgeMinutesKey = "remindersNudgeMinutes"

    /// The Zwei list's id on this device, as chosen in Settings (or made on Connect).
    nonisolated static var savedRemindersZweiListID: String? {
        UserDefaults.standard.string(forKey: remindersZweiListIDKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The Zwei list's name: "Zwei" unless another list was chosen.
    nonisolated static var savedRemindersZweiListTitle: String {
        UserDefaults.standard.string(forKey: remindersZweiListTitleKey).flatMap { $0.isEmpty ? nil : $0 }
            ?? RemindersWriteSettings.defaultListTitle
    }

    /// The default nudge time in minutes after midnight; 09:00 unless changed.
    nonisolated static var savedRemindersNudgeMinutes: Int {
        (UserDefaults.standard.object(forKey: remindersNudgeMinutesKey) as? Int) ?? 9 * 60
    }

    /// What Reminders Writes read at each create: the Zwei list and the default nudge time, in this device's zone.
    nonisolated static var remindersWriteSettings: RemindersWriteSettings {
        let minutes = savedRemindersNudgeMinutes
        return RemindersWriteSettings(
            zweiListID: savedRemindersZweiListID,
            zweiListTitle: savedRemindersZweiListTitle,
            nudgeHour: minutes / 60,
            nudgeMinute: minutes % 60,
            timeZone: .current
        )
    }

    /// Maximum X posts read per user request, as set in Settings. Takes effect immediately.
    nonisolated static var xPostsReadCap: Int {
        let saved = UserDefaults.standard.integer(forKey: xPostsReadCapKey)
        return saved > 0 ? saved : XTools.defaultPostsReadCap
    }

    /// Live X OAuth client backed by the iCloud-synced Keychain token store.
    ///
    /// Uses the local `xClientID` setting when present, and falls back to the client ID synced alongside the tokens
    /// in the Keychain so companion devices work without re-entering the client ID in Settings.
    nonisolated static var xOAuth: XOAuth {
        let clientID = (UserDefaults.standard.string(forKey: xClientIDKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return XOAuth(
            configuration: XOAuthConfiguration(clientID: clientID, redirectURI: xRedirectURI),
            tokenStore: KeychainXTokenStore()
        )
    }

    static let gmailClientIDKey = "gmailOAuthClientID"

    /// The Google OAuth Client ID (public native-app identifier; not a secret), as set in Settings.
    static var gmailClientID: String {
        (UserDefaults.standard.string(forKey: gmailClientIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What every iOS `BGProcessingTask` opens: the Gemini key, Source, the memory cloud, notes and Activity.
    struct BackgroundSetup {
        let key: String
        let source: SourceStore
        let cloud: any MemoryCloudDatabase
        let notes: MemoryNoteStore
        let activity: ActivityStore?

        /// Nil without a saved Gemini key or when Source cannot open: then there is nothing to do.
        static func open() async -> BackgroundSetup? {
            guard let key = try? await KeychainGeminiKeyStore().load(),
                let source = try? await MainActor.run(body: { try liveSource() })
            else { return nil }
            let cloud = makeMemoryCloud(source: source)
            return BackgroundSetup(
                key: key, source: source, cloud: cloud, notes: MemoryNoteStore(cloud: cloud, source: source),
                activity: try? ActivityStore.open(at: source.url, device: source.device))
        }
    }

    /// Runs the memory Writer once from an iOS `BGProcessingTask`.
    nonisolated static func runBackgroundMemoryWriter() async -> Bool {
        guard let setup = await BackgroundSetup.open() else { return true }
        defer { setup.source.close() }
        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: setup.source,
                notes: setup.notes,
                cloud: setup.cloud,
                providers: .gemini(apiKey: setup.key),
                activity: setup.activity,
                monthlyBudgetUSD: { AppModel.monthlyBudgetUSD },
                corePlacement: { AppModel.savedCorePlacement }
            )
        )
        let outcome = await writer.runNow(reason: .backgroundTask)
        switch outcome {
        case .completed, .skipped: return true
        case .failed: return false
        }
    }

    /// Runs overdue Workflow Runs once from the iPhone's `BGProcessingTask`, then books it for the next due time.
    nonisolated static func runBackgroundWorkflows() async -> Bool {
        guard let setup = await BackgroundSetup.open() else { return true }
        defer { setup.source.close() }
        let chat = await MainActor.run {
            AppModel().liveConfiguration(source: setup.source, geminiKey: setup.key)
        }
        let runner = WorkflowRunner(
            workflowRunnerConfiguration(
                source: setup.source, notes: setup.notes, cloud: setup.cloud, activity: setup.activity, chat: chat))
        #if ZWEI_CLOUDKIT
            let existingSync = await MainActor.run { AppModel.runningModel?.sync }
            let backgroundSync: SourceSync?
            if existingSync == nil, setup.source.url != nil {
                let sync = SourceSync(source: setup.source, engineFactory: CloudKitSyncEngine.factory(),
                                      phonePushEnabled: PostAlerts.phonePushEnabled(for:),
                                      suppressMacAlert: PostAlerts.shouldSuppressMacAlert(for:))
                try? await sync.start()
                backgroundSync = sync
            } else { backgroundSync = nil }
        #endif
        #if os(iOS) && ZWEI_CLOUDKIT
            // Each Post this Run writes decides once whether the iPhone alerts or leaves it to a Mac in use.
            await PostAlerts.refreshMacActivity()
        #endif
        let outcomes = await runner.runDue()
        for outcome in outcomes {
            let postID: EntryID?
            switch outcome {
            case .posted(let id), .gaveUp(let id): postID = id
            default: postID = nil
            }
            if let postID, let post = try? setup.source.entry(postID) { await PostAlerts.show(post) }
        }
        if let entries = try? setup.source.entries(after: nil) {
            await PostAlerts.updateBadgeAndClearAcknowledged(entries: entries)
        }
        #if ZWEI_CLOUDKIT
            try? await (existingSync ?? backgroundSync)?.syncNow()
            await backgroundSync?.stop()
        #endif
        BackgroundProcessingTask.workflows.schedule(notBefore: runner.nextDueTime(after: Date()))
        return !outcomes.contains { if case .failed = $0 { true } else { false } }
    }

    nonisolated static func makeMemoryCloud(source: SourceStore) -> any MemoryCloudDatabase {
        #if ZWEI_CLOUDKIT
            if source.url != nil {
                return CloudKitMemoryDatabase()
            }
        #endif
        return InMemoryMemoryCloudDatabase()
    }

    /// A model on in-memory Source and a scripted fake Gemini, for previews.
    static func preview() -> AppModel {
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(initial: "preview"))
        let gemini = ScriptedProvider(id: Brain.provider, models: Brain.geminiBrains.map(\.modelID), tokensPerSecond: 30)
        gemini.script(.text("Here is a streamed answer from the fake Hydrogen."))
        Task {
            await model.start(
                source: { try SourceStore.open(at: nil, device: DeviceID("preview")) },
                configuration: { source, _ in TurnRunner.Configuration(source: source, providers: .scripted([gemini])) })
            model.send("Hello, Zwei")
        }
        return model
    }
}

/// A Workflow Run shown in the Chat: running now on this device, or just ended without a Post.
struct WorkflowRunStatus: Identifiable, Equatable {
    enum Phase: Equatable {
        case running
        /// Ended with nothing worth posting.
        case quiet
        /// The attempt failed; a retry may follow, and the last attempt posts a failure notice.
        case failed
    }

    let id: String
    let name: String
    var phase: Phase
}
