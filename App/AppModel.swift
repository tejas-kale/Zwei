import AuthenticationServices
import Foundation
import Observation
import ZweiDomain
import ZweiEngine

/// The views' state: a fold of the engine's events. Views read it and call its intents; it never decides anything
/// itself.
///
/// A stub after the delete-first sweep: one Chat, kept in memory for the life of the app, answered by one Apple
/// model. Connections (Gmail, X, GitHub) keep their OAuth and Keychain stores.
@MainActor @Observable
final class AppModel {
    /// The one Chat, once the engine has opened.
    private(set) var chat: ChatID?
    private(set) var messages: [ChatID: [ChatMessage]] = [:]
    /// The last intent that failed, for an alert.
    var lastError: String?
    private(set) var isReady = false
    /// Which connections are not set up.
    private(set) var missingSetup: [SetupGap] = []
    /// Whether X OAuth tokens are currently stored in the Keychain.
    private(set) var isXConnected = false
    /// Whether a GitHub Personal Access Token is currently stored in the Keychain.
    private(set) var isGitHubConnected = false

    /// Settings state owned by `AppModel` and persisted to `UserDefaults`.
    private(set) var gmailClientIDText: String
    private(set) var xClientIDText: String
    private(set) var xPostsReadCap: Int

    private var engine: ChatEngine?
    private var listener: Task<Void, Never>?
    private let webAuthSession = WebAuthSession()
    /// Gmail OAuth client (tokens kept only in the Keychain, synced through iCloud Keychain).
    private let gmailOAuth: GmailOAuthClient
    /// Read-only Gmail client used by the engine's Gmail tools.
    private let gmailClient: any GmailClient
    private(set) var isGmailConnected = false
    private(set) var isConnectingGmail = false
    /// Temporary user message IDs shown optimistically before `ChatEngine.send` finishes.
    private var pendingUserMessageIDs: [ChatID: MessageID] = [:]
    /// Chats where `send` has been triggered and we are waiting for the assistant's streaming message to begin.
    private var preparingReplyChats: Set<ChatID> = []

    init() {
        let defaults = UserDefaults.standard
        self.gmailClientIDText = defaults.string(forKey: Self.gmailClientIDKey) ?? ""
        self.xClientIDText = defaults.string(forKey: Self.xClientIDKey) ?? ""
        let savedCap = defaults.integer(forKey: Self.xPostsReadCapKey)
        self.xPostsReadCap = savedCap > 0 ? savedCap : XTools.defaultPostsReadCap

        let oauth = GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: Self.gmailClientID),
            tokenStore: KeychainGmailTokenStore(service: "com.tejaskale.zwei.gmail", synchronizable: true))
        self.gmailOAuth = oauth
        self.gmailClient = HTTPGmailClient(oauth: oauth)
    }

    /// Opens the engine, starts the one Chat and follows the engine's events.
    func start(_ configuration: () throws -> ChatEngine.Configuration) async {
        guard engine == nil else { return }
        do {
            let configuration = try configuration()
            let engine = try await ChatEngine.open(configuration)
            self.engine = engine
            await backfillSyncedClientIDs()
            isGmailConnected = (try? await gmailOAuth.isConnected()) ?? false
            isXConnected = (try? await KeychainXTokenStore().load()) != nil
            isGitHubConnected = (try? await KeychainGitHubTokenStore().load()) != nil
            await engine.updateConnections(
                ChatEngine.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
            missingSetup = engine.missingSetup
            let events = await engine.events()
            listener = Task { [weak self] in
                for await event in events { self?.apply(event) }
            }
            chat = try await engine.newChat(title: "Zwei").id
            isReady = true
        } catch {
            lastError = "Zwei could not start: \(error)"
        }
    }

    func apply(_ event: ChatEvent) {
        switch event {
        case .chatListChanged, .toolCalled:
            break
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
        case .setupStatusChanged(let gaps):
            missingSetup = gaps
        }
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

    func send(_ text: String, in chat: ChatID) {
        let optimistic = ChatMessage(chatID: chat, role: .user, text: text, status: .complete, createdAt: Date())
        pendingUserMessageIDs[chat] = optimistic.id
        preparingReplyChats.insert(chat)
        messages[chat, default: []].append(optimistic)
        Task {
            let sent = await perform { try await $0.send(text, in: chat) }
            if sent == nil {
                if pendingUserMessageIDs.removeValue(forKey: chat) == optimistic.id {
                    messages[chat]?.removeAll { $0.id == optimistic.id }
                }
                preparingReplyChats.remove(chat)
            }
        }
    }

    func stop(in chat: ChatID) {
        Task { await perform { try await $0.stop(in: chat) } }
    }

    func retry(in chat: ChatID) {
        Task { await perform { try await $0.retry(in: chat) } }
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
    /// The app's engine: one Apple model and the kit's working state in Application Support.
    func liveConfiguration() throws -> ChatEngine.Configuration {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Zwei", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return ChatEngine.Configuration(
            workingState: .sqlite(support.appendingPathComponent("working-state.sqlite")),
            providers: .apple,
            model: Self.model,
            tools: GmailTools.tools(client: gmailClient)
                + XTools.make(
                    client: LiveXClient(oauthProvider: { AppModel.xOAuth }),
                    postsReadCap: { AppModel.xPostsReadCap }
                )
                + GitHubTools.make(client: LiveGitHubClient()),
            connections: ChatEngine.ConnectionStatus(gmailConnected: isGmailConnected, xConnected: isXConnected))
    }

    /// The one model every call goes to. Private Cloud Compute needs Apple's entitlement, which builds declare with
    /// the `ZWEI_PCC` compilation condition (see docs/dev.md); without it, Apple's on-device model.
    static var model: ModelID {
        #if ZWEI_PCC
            .applePrivateCloudCompute
        #else
            .appleOnDevice
        #endif
    }

    static let docsURL = URL(string: "https://tejas-kale.github.io/Zwei/")!
    static let connectionsDocsURL = URL(string: "https://tejas-kale.github.io/Zwei/connections/")!

    nonisolated static let xClientIDKey = "xClientID"
    nonisolated static let xPostsReadCapKey = "xPostsReadCap"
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
        apple.script(.text("Here is a streamed answer from the fake on-device model."))
        Task {
            await model.start {
                ChatEngine.Configuration(workingState: .inMemory, providers: .scripted([apple]), model: .appleOnDevice)
            }
            if let chat = model.chat { model.send("Hello, Zwei", in: chat) }
        }
        return model
    }
}
