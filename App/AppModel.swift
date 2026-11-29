import AuthenticationServices
import Foundation
import Observation
import ZweiApple
import ZweiCloud
import ZweiDomain
import ZweiEngine
#if os(iOS)
    import UIKit
#endif

/// The views' state: a fold of the engine's events. Views read it and call its intents; it never decides anything
/// itself.
@MainActor @Observable
final class AppModel {
    private(set) var chats: [ChatSummary] = []
    private(set) var messages: [ChatID: [ChatMessage]] = [:]
    /// The label of the message being typed in each chat, as the chip shows it.
    private(set) var draftLabels: [ChatID: DraftLabel] = [:]
    /// The approval card waiting in each chat, if any.
    private(set) var approvals: [ChatID: ApprovalRequest] = [:]
    /// The last intent that failed, for an alert.
    var lastError: String?
    private(set) var isReady = false
    /// What is not set up, and what routing falls back to without it.
    private(set) var missingSetup: [SetupGap] = []
    /// Whether the Mac's LM Studio model is reachable right now.
    private(set) var macReachability: MacReachability = .notConfigured
    /// Whether X OAuth tokens are currently stored in the Keychain.
    private(set) var isXConnected = false
    /// Whether a GitHub Personal Access Token is currently stored in the Keychain.
    private(set) var isGitHubConnected = false

    /// Settings state owned by `AppModel` and persisted to `UserDefaults`.
    private(set) var openRouterModelsText: String
    private(set) var openRouterModels: [String]
    private(set) var lmStudioAddress: String
    private(set) var lmStudioModel: String
    private(set) var gmailClientIDText: String
    private(set) var xClientIDText: String
    private(set) var xPostsReadCap: Int

    /// User-selected preferred model from the composer picker (`nil` means Auto by privacy tier).
    var preferredModel: ModelID? = nil

    /// Live-fetched model catalogs and connection diagnostics for Settings.
    private(set) var lmStudioAvailableModels: [String] = []
    private(set) var isFetchingLMStudioModels = false
    private(set) var lmStudioDiagnostic: String? = nil
    private(set) var openRouterCatalog: [OpenRouterModelInfo] = []
    private(set) var isFetchingOpenRouterModels = false
    private(set) var openRouterFetchError: String? = nil

    private var engine: ChatEngine?
    private var listener: Task<Void, Never>?
    private let webAuthSession = WebAuthSession()
    /// The audit log the engine writes to, for the audit log screen.
    private(set) var auditLog: (any AuditLog)?
    /// The CloudKit-backed chat store when running a signed build with `ZWEI_CLOUDKIT`.
    private var syncedChatStore: SyncedChatStore?
    /// Latest iCloud chat sync status, or `nil` in unsigned local-only builds.
    private(set) var cloudSyncStatus: CloudSyncStatus?
    /// Whether a manual sync triggered from Settings is currently running.
    private(set) var isSyncingNow = false
    /// Platform-specific on-device Gemma 4 specification (E2B on iOS, E4B on macOS).
    let localGemmaSpec = LocalGemmaSpec.current
    /// On-device MLX Gemma 4 model store & runner.
    private let mlxModelStore = MLXModelStore()
    /// User-configured order of models to try for Private (P2) chats.
    private(set) var p2ModelOrder: [P2RouteStep]
    /// Download/ready state of the on-device Gemma 4 model.
    private(set) var localGemmaState: LocalGemmaState = .notDownloaded
    private var localGemmaTask: Task<Void, Never>?
    /// Local-only store for email summary comparison ratings (no email content).
    private(set) var summaryRatingStore: any SummaryRatingStore
    /// Gmail OAuth client (tokens kept only in the Keychain, synced through iCloud Keychain).
    private let gmailOAuth: GmailOAuthClient
    /// Read-only Gmail client shared by the engine's Gmail tools and the summary test screen.
    private let gmailClient: any GmailClient
    private(set) var isGmailConnected = false
    private(set) var isConnectingGmail = false
    /// Temporary user message IDs shown optimistically before `ChatEngine.send` finishes classifying/saving.
    private var pendingUserMessageIDs: [ChatID: MessageID] = [:]
    /// Chats where `send` has been triggered and we are waiting for the assistant's streaming message to begin.
    private var preparingReplyChats: Set<ChatID> = []

    init(summaryRatingStore: any SummaryRatingStore = InMemorySummaryRatingStore()) {
        let defaults = UserDefaults.standard
        let savedOpenRouterText = defaults.string(forKey: Self.openRouterModelsKey) ?? ""
        self.openRouterModelsText = savedOpenRouterText
        self.openRouterModels = Self.parseOpenRouterModels(savedOpenRouterText)
        self.lmStudioAddress = defaults.string(forKey: Self.lmStudioAddressKey) ?? Self.defaultLMStudioAddress
        self.lmStudioModel = defaults.string(forKey: Self.lmStudioModelKey) ?? ""
        self.gmailClientIDText = defaults.string(forKey: Self.gmailClientIDKey) ?? ""
        self.xClientIDText = defaults.string(forKey: Self.xClientIDKey) ?? ""
        let savedCap = defaults.integer(forKey: Self.xPostsReadCapKey)
        self.xPostsReadCap = savedCap > 0 ? savedCap : XTools.defaultPostsReadCap
        self.p2ModelOrder = Self.loadP2ModelOrder(from: defaults)

        let oauth = GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: Self.gmailClientID),
            tokenStore: KeychainGmailTokenStore(service: "com.tejaskale.zwei.gmail", synchronizable: true))
        self.gmailOAuth = oauth
        self.gmailClient = HTTPGmailClient(oauth: oauth)
        self.summaryRatingStore = summaryRatingStore
    }

    /// Opens the engine and starts following its events.
    func start(_ configuration: () throws -> ChatEngine.Configuration) async {
        guard engine == nil else { return }
        do {
            let configuration = try configuration()
            auditLog = configuration.auditLog
            syncedChatStore = configuration.store as? SyncedChatStore
            let engine = try await ChatEngine.open(configuration)
            self.engine = engine
            if await mlxModelStore.isMarkedDownloaded {
                localGemmaState = .ready
                await engine.updateLocalGemmaModel(localGemmaSpec.modelID)
            }
            cloudSyncStatus = await syncedChatStore?.status
            await backfillSyncedClientIDs()
            isGmailConnected = (try? await gmailOAuth.isConnected()) ?? false
            isXConnected = (try? await KeychainXTokenStore().load()) != nil
            isGitHubConnected = (try? await KeychainGitHubTokenStore().load()) != nil
            await engine.updateConnections(
                ChatEngine.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
            missingSetup = engine.missingSetup
            let events = await engine.events()
            for chat in await engine.chats() {
                messages[chat.id] = try await engine.messages(in: chat.id)
            }
            for approval in await engine.pendingApprovals() { approvals[approval.chatID] = approval }
            listener = Task { [weak self] in
                for await event in events { self?.apply(event) }
            }
            isReady = true
            Task { _ = await engine.checkMacReachability() }
        } catch {
            lastError = "Zwei could not start: \(error)"
        }
    }

    func apply(_ event: ChatEvent) {
        switch event {
        case .chatListChanged(let list):
            chats = list
        case .chatDeleted(let chat):
            messages[chat] = nil
            pendingUserMessageIDs[chat] = nil
            preparingReplyChats.remove(chat)
        case .messageAdded(let message):
            if message.role == .user, let pendingID = pendingUserMessageIDs.removeValue(forKey: message.chatID),
                let index = messages[message.chatID]?.lastIndex(where: { $0.id == pendingID })
            {
                messages[message.chatID]?[index] = message
            } else {
                messages[message.chatID, default: []].append(message)
            }
            if message.role == .assistant {
                preparingReplyChats.remove(message.chatID)
            }
        case .replyDelta(let chat, let id, let delta):
            guard let index = messages[chat]?.lastIndex(where: { $0.id == id }) else { return }
            messages[chat]?[index].text += delta
        case .messageUpdated(let message):
            guard let index = messages[message.chatID]?.lastIndex(where: { $0.id == message.id }) else { return }
            messages[message.chatID]?[index] = message
        case .draftLabelChanged(let chat, let draft):
            draftLabels[chat] = draft
        case .chatTierRaised:
            // The chat list's summaries carry the tier, and a list change follows.
            break
        case .toolCalled:
            break
        case .approvalRequested(let approval):
            preparingReplyChats.remove(approval.chatID)
            approvals[approval.chatID] = approval
        case .approvalEnded(let id):
            approvals = approvals.filter { $0.value.id != id }
        case .macReachabilityChanged(let status):
            macReachability = status
        case .setupStatusChanged(let gaps):
            missingSetup = gaps
        }
    }

    /// The chip's label for `text`: the engine's label once it has classified this text, else P2 (fail closed).
    func draftLabel(for text: String, in chat: ChatID) -> DraftLabel? {
        guard let draft = draftLabels[chat], draft.text == text else { return nil }
        return draft
    }

    func messages(in chat: ChatID) -> [ChatMessage] { messages[chat] ?? [] }

    /// Whether the chat's last reply is still being written or about to start.
    func isReplying(in chat: ChatID) -> Bool {
        preparingReplyChats.contains(chat) || messages(in: chat).last?.status == .streaming
    }

    /// Whether a prompt was just sent and the assistant's streaming placeholder has not arrived yet.
    func isPreparingReply(in chat: ChatID) -> Bool {
        preparingReplyChats.contains(chat)
    }

    // MARK: Intents

    func newChat() async -> ChatID? {
        await perform { try await $0.newChat().id }
    }

    func rename(_ chat: ChatID, to title: String) {
        Task { await perform { try await $0.rename(chat, to: title) } }
    }

    func delete(_ chat: ChatID) {
        Task { await perform { try await $0.delete(chat) } }
    }

    func send(_ text: String, label: Tier, in chat: ChatID) {
        draftLabels[chat] = nil
        let chosen = preferredModel
        let optimistic = ChatMessage(
            chatID: chat, role: .user, text: text, label: label, status: .complete, createdAt: Date())
        pendingUserMessageIDs[chat] = optimistic.id
        preparingReplyChats.insert(chat)
        messages[chat, default: []].append(optimistic)
        Task {
            let sent = await perform { try await $0.send(text, label: label, preferredModel: chosen, in: chat) }
            if sent == nil {
                if pendingUserMessageIDs.removeValue(forKey: chat) == optimistic.id {
                    messages[chat]?.removeAll { $0.id == optimistic.id }
                }
                preparingReplyChats.remove(chat)
            }
        }
    }

    /// The models currently available to pick from in the chat composer.
    var availablePickerModels: [ModelID] {
        var list: [ModelID] = []
        if isOpenRouterKeyConfigured {
            list.append(contentsOf: openRouterModels.map(ModelID.openRouter))
        }
        let trimmedMac = lmStudioModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMac.isEmpty, LMStudio.normalizedBaseURL(from: lmStudioAddress) != nil {
            list.append(.lmStudio(trimmedMac))
        }
        if Self.privateCloudCompute == .entitled {
            list.append(.applePrivateCloudCompute)
        }
        if localGemmaState.isReady {
            list.append(localGemmaSpec.modelID)
        }
        list.append(.appleOnDevice)
        return list
    }

    /// Downloads (if needed) and loads the platform's on-device Gemma 4 model into memory.
    func downloadLocalGemma() {
        guard localGemmaTask == nil else { return }
        localGemmaState = .downloading(progress: 0)
        #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = true
        #endif
        localGemmaTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.localGemmaTask = nil
                #if os(iOS)
                    UIApplication.shared.isIdleTimerDisabled = false
                #endif
            }
            do {
                try await self.mlxModelStore.load { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.localGemmaState {
                            self.localGemmaState = progress >= 0.99 ? .loading : .downloading(progress: progress)
                        }
                    }
                }
                self.localGemmaState = .ready
                await self.engine?.updateLocalGemmaModel(self.localGemmaSpec.modelID)
            } catch is CancellationError {
                self.localGemmaState = .notDownloaded
            } catch {
                self.localGemmaState = .failed(error.localizedDescription)
            }
        }
    }

    /// Cancels an in-progress Gemma 4 download.
    func cancelLocalGemmaDownload() {
        localGemmaTask?.cancel()
        localGemmaTask = nil
        localGemmaState = .notDownloaded
    }

    /// Unloads and deletes cached Gemma 4 weights from disk.
    func deleteLocalGemma() async {
        localGemmaTask?.cancel()
        localGemmaTask = nil
        await mlxModelStore.unloadAndDelete()
        localGemmaState = .notDownloaded
        if preferredModel == localGemmaSpec.modelID {
            preferredModel = nil
        }
        await engine?.updateLocalGemmaModel(nil)
    }

    /// Labels the draft as it is typed. Call it debounced.
    func labelDraft(_ text: String, in chat: ChatID) async {
        guard let engine else { return }
        await engine.labelDraft(text, in: chat)
    }

    /// Flips the chip. Lowering needs `confirmed`, which the view asks for.
    func relabel(to tier: Tier, confirmed: Bool = false, in chat: ChatID) {
        Task { await perform { try await $0.relabel(to: tier, confirmed: confirmed, in: chat) } }
    }

    func stop(in chat: ChatID) {
        Task { await perform { try await $0.stop(in: chat) } }
    }

    func retry(in chat: ChatID) {
        Task { await perform { try await $0.retry(in: chat) } }
    }

    /// Whether the chat's last answer was written by an inbuilt on-device model and can be forked to the Mac model.
    func canForkToMac(in chat: ChatID) -> Bool {
        guard !isReplying(in: chat) else { return false }
        let trimmedMac = lmStudioModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMac.isEmpty, LMStudio.normalizedBaseURL(from: lmStudioAddress) != nil else { return false }
        guard let last = messages(in: chat).last, last.role == .assistant, last.status == .complete,
            let author = last.author
        else { return false }
        return author == .appleOnDevice || author.provider == ModelID.localProvider
    }

    /// Forks the conversation to the Mac model, archiving the older conversation on record in the backend.
    func forkToMac(in chat: ChatID) async -> ChatID? {
        guard let engine else { return nil }
        guard let forked = await perform({ try await $0.forkToMac(in: chat) }) else { return nil }
        if let loaded = try? await engine.messages(in: forked.id) {
            messages[forked.id] = loaded
        }
        return forked.id
    }

    func moveP2StepUp(_ step: P2RouteStep) async {
        guard let idx = p2ModelOrder.firstIndex(of: step), idx > 0 else { return }
        p2ModelOrder.swapAt(idx, idx - 1)
        Self.saveP2ModelOrder(p2ModelOrder)
        await engine?.updateP2ModelOrder(p2ModelOrder)
    }

    func moveP2StepDown(_ step: P2RouteStep) async {
        guard let idx = p2ModelOrder.firstIndex(of: step), idx + 1 < p2ModelOrder.count else { return }
        p2ModelOrder.swapAt(idx, idx + 1)
        Self.saveP2ModelOrder(p2ModelOrder)
        await engine?.updateP2ModelOrder(p2ModelOrder)
    }

    /// The chat's tier: P2 once anything sensitive has been in it. It never falls.
    func tier(of chat: ChatID) -> Tier { chats.first { $0.id == chat }?.tier ?? .p1 }

    /// Approves the one OpenRouter call the chat's approval card shows.
    func approve(_ approval: ApprovalRequest) {
        Task { await perform { try await $0.approve(approval.id) } }
    }

    /// Denies the OpenRouter call the chat's approval card shows; the reply ends without an answer.
    func deny(_ approval: ApprovalRequest) {
        Task { await perform { try await $0.deny(approval.id) } }
    }

    /// Re-asks the chat's last question of a stronger model (OpenRouter), replacing the answer.
    func askStronger(in chat: ChatID) {
        Task { await perform { try await $0.askStronger(in: chat) } }
    }

    /// Whether the chat's last answer can be re-asked of a stronger model: a settled answer in a P0 or P1
    /// chat that OpenRouter did not already write. The engine has the final say.
    func canAskStronger(in chat: ChatID) -> Bool {
        let messages = messages(in: chat)
        guard let last = messages.last, last.role == .assistant, last.status != .streaming,
            last.author?.provider != ModelID.openRouterProvider,
            messages.contains(where: { $0.role == .user })
        else { return false }
        return tier(of: chat) < .p2
    }

    /// Whether an OpenRouter API key is currently stored in the Keychain.
    var isOpenRouterKeyConfigured: Bool { !missingSetup.contains(.openRouterKeyMissing) }

    /// Picks up chats and audit records other devices changed, refreshes connection status and Mac reachability.
    func refresh() async {
        guard let engine else { return }
        // A failed refresh (offline, no iCloud account) is retried next time; it is not worth an alert.
        try? await engine.refresh()
        if let syncedAudit = auditLog as? SyncedAuditLog {
            await syncedAudit.refresh()
        }
        cloudSyncStatus = await syncedChatStore?.status
        isGmailConnected = (try? await gmailOAuth.isConnected()) ?? isGmailConnected
        isXConnected = (try? await KeychainXTokenStore().load()) != nil
        isGitHubConnected = (try? await KeychainGitHubTokenStore().load()) != nil
        await syncConnectionStatusToEngine()
        _ = await engine.checkMacReachability()
    }

    /// Manually triggers an immediate iCloud sync and updates `cloudSyncStatus`.
    func syncNow() async {
        guard !isSyncingNow else { return }
        isSyncingNow = true
        defer { isSyncingNow = false }
        await refresh()
    }

    /// Probes the configured Mac LM Studio server now and captures any diagnostic message.
    func checkMacReachability() async {
        guard let engine else { return }
        _ = await engine.checkMacReachability()
        if let config = Self.lmStudioConfiguration(address: lmStudioAddress, model: lmStudioModel) {
            let result = await config.probeWithDiagnostics()
            lmStudioDiagnostic = result.detail
        }
    }

    /// Fetches available models from an LM Studio address (`GET <base>/v1/models`) without requiring a saved model
    /// name first.
    func fetchLMStudioModels(address: String) async {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        isFetchingLMStudioModels = true
        lmStudioDiagnostic = nil
        defer { isFetchingLMStudioModels = false }
        do {
            let baseURL = try LMStudio.validatedBaseURL(from: trimmed)
            let fetched = try await LMStudio.fetchModels(baseURL: baseURL)
            lmStudioAvailableModels = fetched
            if fetched.isEmpty {
                lmStudioDiagnostic = "Connected, but no models are loaded in LM Studio."
            }
        } catch {
            lmStudioAvailableModels = []
            lmStudioDiagnostic = error.localizedDescription
        }
    }

    /// Saves the Mac LM Studio address and model and updates the running engine live.
    func updateLMStudio(address: String, model: String) async {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        lmStudioAddress = trimmedAddress
        lmStudioModel = trimmedModel
        UserDefaults.standard.set(trimmedAddress, forKey: Self.lmStudioAddressKey)
        UserDefaults.standard.set(trimmedModel, forKey: Self.lmStudioModelKey)
        if !trimmedAddress.isEmpty {
            do {
                _ = try LMStudio.validatedBaseURL(from: trimmedAddress)
                lmStudioDiagnostic = nil
            } catch {
                lmStudioDiagnostic = error.localizedDescription
            }
        } else {
            lmStudioDiagnostic = nil
        }
        let config = Self.lmStudioConfiguration(address: trimmedAddress, model: trimmedModel)
        await perform { try await $0.configureLMStudio(config) }
        if let config {
            let result = await config.probeWithDiagnostics()
            lmStudioDiagnostic = result.detail
        }
        if let engine { missingSetup = engine.missingSetup }
    }

    /// Fetches the public catalog of models from OpenRouter (`GET https://openrouter.ai/api/v1/models`).
    func fetchOpenRouterCatalog() async {
        isFetchingOpenRouterModels = true
        openRouterFetchError = nil
        defer { isFetchingOpenRouterModels = false }
        do {
            openRouterCatalog = try await OpenRouter.fetchModels()
        } catch {
            openRouterFetchError = error.localizedDescription
        }
    }

    /// Saves the ordered OpenRouter model list and applies it live (no relaunch needed).
    func setOpenRouterModels(_ models: [String]) async {
        var seen = Set<String>()
        let cleaned = models
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let effective = cleaned.isEmpty ? ["anthropic/claude-sonnet-4.5"] : cleaned
        openRouterModels = effective
        openRouterModelsText = effective.joined(separator: "\n")
        UserDefaults.standard.set(openRouterModelsText, forKey: Self.openRouterModelsKey)
        await perform { try await $0.configureOpenRouterModels(effective) }
        if let engine { missingSetup = engine.missingSetup }
    }

    func addOpenRouterModel(_ id: String) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !openRouterModels.contains(trimmed) else { return }
        await setOpenRouterModels(openRouterModels + [trimmed])
    }

    func removeOpenRouterModel(_ id: String) async {
        let remaining = openRouterModels.filter { $0 != id }
        guard !remaining.isEmpty else { return }
        if preferredModel == .openRouter(id) { preferredModel = nil }
        await setOpenRouterModels(remaining)
    }

    func moveOpenRouterModelUp(_ id: String) async {
        guard let index = openRouterModels.firstIndex(of: id), index > 0 else { return }
        var copy = openRouterModels
        copy.swapAt(index, index - 1)
        await setOpenRouterModels(copy)
    }

    /// Saves the ordered OpenRouter model list from multiline text and applies it live.
    func updateOpenRouterModels(_ text: String) {
        openRouterModelsText = text
        let parsed = Self.parseOpenRouterModels(text)
        openRouterModels = parsed
        UserDefaults.standard.set(text, forKey: Self.openRouterModelsKey)
        Task {
            await perform { try await $0.configureOpenRouterModels(parsed) }
            if let engine { missingSetup = engine.missingSetup }
        }
    }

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

    /// Saves the OpenRouter key to the Keychain (synced through iCloud Keychain), or removes it when empty.
    func setOpenRouterKey(_ key: String) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        await perform { try await $0.setOpenRouterKey(trimmed.isEmpty ? nil : trimmed) }
        if let engine { missingSetup = engine.missingSetup }
    }

    /// Checks whether X tokens are currently stored in the Keychain.
    func refreshXConnectionStatus() async {
        isXConnected = (try? await KeychainXTokenStore().load()) != nil
        await syncConnectionStatusToEngine()
    }

    private func syncConnectionStatusToEngine() async {
        guard let engine else { return }
        await engine.updateConnections(
            ChatEngine.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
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

    /// Connects Gmail via Google Sign-In / OAuth 2.0 with PKCE (`gmail.readonly` only).
    func connectGmail(clientID: String) async {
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
            await gmailOAuth.updateConfiguration(config)
            let authRequest = GmailOAuth.makeAuthorizationRequest(configuration: config)
            let callbackURL = try await webAuthSession.authenticate(
                url: authRequest.url, callbackScheme: config.callbackScheme)
            _ = try await gmailOAuth.handleCallback(url: callbackURL, matching: authRequest)
            isGmailConnected = true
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

    /// Disconnects Gmail and removes its tokens from the Keychain.
    func disconnectGmail() async {
        do {
            try await gmailOAuth.disconnect()
            isGmailConnected = false
            await syncConnectionStatusToEngine()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Every audit record, newest first.
    func auditRecords() async -> [AuditRecord] {
        do {
            return try await auditLog?.records().reversed() ?? []
        } catch {
            lastError = "The audit log could not be read: \(error)"
            return []
        }
    }

    /// Lists recent Gmail messages for the email summary comparison screen (read-only).
    func listRecentEmails(maxResults: Int = 30) async throws -> [GmailMessageSummary] {
        try await gmailClient.listRecentMessages(maxResults: maxResults)
    }

    /// Reads a single Gmail message by ID (read-only), recording any failure on `lastError`.
    func readEmail(id: String) async -> GmailMessage? {
        do {
            return try await gmailClient.readMessage(id: id)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Summarises a single email on the requested Apple model (on-device or PCC only; never OpenRouter).
    func summariseEmail(_ email: GmailMessage, on target: SummaryTarget) async -> EmailSummaryResult? {
        guard let engine else { return nil }
        return await engine.summariseEmail(email, on: target)
    }

    /// Appends one content-free rating record to the local rating store.
    func saveSummaryRating(_ record: SummaryRatingRecord) async {
        do {
            try await summaryRatingStore.append(record)
        } catch {
            lastError = "Could not save rating: \(error)"
        }
    }

    /// Every saved email summary rating, oldest first.
    func summaryRatings() async -> [SummaryRatingRecord] {
        do {
            return try await summaryRatingStore.records()
        } catch {
            lastError = "Could not load summary ratings: \(error)"
            return []
        }
    }

    private func perform<T>(_ intent: (ChatEngine) async throws -> T) async -> T? {
        guard let engine else { return nil }
        do {
            return try await intent(engine)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }
}

extension AppModel {
    /// The iCloud container chats sync through.
    static let cloudKitContainer = "iCloud.com.tejaskale.zwei"

    /// Whether this build was compiled with CloudKit chat sync enabled (requires a signed build).
    static var isCloudSyncEnabled: Bool {
        #if ZWEI_CLOUDKIT
            true
        #else
            false
        #endif
    }

    /// The app's engine: Apple's models, chats as JSON files and the kit's working state in Application Support.
    ///
    /// Signed builds sync chats through the iCloud private database. Unsigned builds (`CODE_SIGNING_ALLOWED=NO`) lack
    /// the iCloud entitlement, without which CloudKit crashes the app, so `project.yml` compiles them without
    /// `ZWEI_CLOUDKIT` and they keep chats on the device only.
    func liveConfiguration() throws -> ChatEngine.Configuration {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Zwei", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        summaryRatingStore = JSONLinesSummaryRatingStore(
            file: support.appendingPathComponent("summary-ratings.jsonl"))
        let local = JSONFileChatStore(directory: support.appendingPathComponent("Chats", isDirectory: true))
        let localAudit = JSONLinesAuditLog(file: support.appendingPathComponent("audit-log.jsonl"))
        #if ZWEI_CLOUDKIT
            let cloud = CloudKitDatabase(containerIdentifier: Self.cloudKitContainer)
            let store: any ChatStore = SyncedChatStore(local: local, cloud: cloud)
            let auditLog: any AuditLog = SyncedAuditLog(local: localAudit, cloud: cloud)
        #else
            let store: any ChatStore = local
            let auditLog: any AuditLog = localAudit
        #endif
        return ChatEngine.Configuration(
            store: store,
            workingState: .sqlite(support.appendingPathComponent("working-state.sqlite")),
            providers: .apple,
            routing: .byTier(privateCloudCompute: Self.privateCloudCompute),
            labelling: Labelling(
                classifier: OnDeviceClassifier(),
                // Training examples hold message text: device-local, never synced.
                examples: JSONLinesTrainingExampleStore(url: support.appendingPathComponent("training-examples.jsonl"))),
            openRouter: OpenRouter(models: Self.openRouterModels),
            lmStudio: Self.lmStudioConfiguration,
            localRunner: mlxModelStore,
            p2ModelOrder: p2ModelOrder,
            // The OpenRouter key: Keychain only, synced through iCloud Keychain.
            credentials: .keychain(service: "com.tejaskale.zwei.models"),
            auditLog: auditLog,
            tools: GmailTools.tools(client: gmailClient)
                + XTools.make(
                    client: LiveXClient(oauthProvider: { AppModel.xOAuth }),
                    postsReadCap: { AppModel.xPostsReadCap }
                )
                + GitHubTools.make(client: LiveGitHubClient()),
            connections: ChatEngine.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
    }

    /// Whether this build holds Apple's Private Cloud Compute entitlement. Its key is not known until Apple grants it,
    /// so builds declare it with the `ZWEI_PCC` compilation condition (see docs/dev.md); without it P0 and P1 go to
    /// OpenRouter and Settings says so.
    static var privateCloudCompute: ChatEngine.Configuration.PrivateCloudComputeAccess {
        #if ZWEI_PCC
            .entitled
        #else
            .missingEntitlement
        #endif
    }

    /// The OpenRouter models, most preferred first, as set in Settings.
    static var openRouterModels: [String] {
        parseOpenRouterModels(UserDefaults.standard.string(forKey: openRouterModelsKey) ?? "")
    }

    static func parseOpenRouterModels(_ text: String) -> [String] {
        let models = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return models.isEmpty ? ["anthropic/claude-sonnet-4.5"] : models
    }

    static let docsURL = URL(string: "https://tejas-kale.github.io/Zwei/")!
    static let modelsDocsURL = URL(string: "https://tejas-kale.github.io/Zwei/models/")!
    static let connectionsDocsURL = URL(string: "https://tejas-kale.github.io/Zwei/connections/")!

    static let openRouterModelsKey = "openRouterModels"
    static let lmStudioAddressKey = "lmStudioAddress"
    static let lmStudioModelKey = "lmStudioModel"

    /// Default LM Studio address: local LM Studio on Mac (including iOS-on-Mac), empty on iPhone/iPad until a
    /// Tailscale address is entered.
    static var defaultLMStudioAddress: String {
        LMStudio.defaultAllowLoopback ? LMStudio.localDefaultAddress : ""
    }

    /// The configured Mac LM Studio provider, or `nil` when either address or model is not set.
    static var lmStudioConfiguration: LMStudio? {
        let address = UserDefaults.standard.string(forKey: lmStudioAddressKey) ?? defaultLMStudioAddress
        let model = UserDefaults.standard.string(forKey: lmStudioModelKey) ?? ""
        return lmStudioConfiguration(address: address, model: model)
    }

    static func lmStudioConfiguration(address: String, model: String) -> LMStudio? {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty, let url = LMStudio.normalizedBaseURL(from: address) else { return nil }
        return LMStudio(baseURL: url, model: trimmedModel)
    }

    nonisolated static let xClientIDKey = "xClientID"
    nonisolated static let xPostsReadCapKey = "xPostsReadCap"
    nonisolated static let p2ModelOrderKey = "zwei.p2ModelOrder"

    nonisolated static func loadP2ModelOrder(from defaults: UserDefaults = .standard) -> [P2RouteStep] {
        guard let raw = defaults.stringArray(forKey: p2ModelOrderKey) else { return P2RouteStep.defaultOrder }
        var steps = raw.compactMap(P2RouteStep.init(rawValue:))
        for fallback in P2RouteStep.defaultOrder where !steps.contains(fallback) {
            steps.append(fallback)
        }
        return steps
    }

    nonisolated static func saveP2ModelOrder(_ order: [P2RouteStep], to defaults: UserDefaults = .standard) {
        defaults.set(order.map(\.rawValue), forKey: p2ModelOrderKey)
    }
    nonisolated static let xRedirectURI = URL(string: "zwei://oauth/x")!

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

    /// A model on a scripted fake, for previews.
    static func preview() -> AppModel {
        let model = AppModel()
        let apple = ScriptedProvider(id: "apple", models: ["on-device", "private-cloud-compute"], tokensPerSecond: 30)
        apple.script(.text("Here is a streamed answer from the fake Private Cloud Compute model."))
        Task {
            await model.start {
                ChatEngine.Configuration(
                    store: InMemoryChatStore(), workingState: .inMemory, providers: .scripted([apple]),
                    routing: .byTier(privateCloudCompute: .entitled))
            }
            if let chat = await model.newChat() { model.send("Hello, Zwei", label: .p1, in: chat) }
        }
        return model
    }
}
