import Foundation
import ZweiDomain

public struct GoogleConnectorAccount: Sendable, Identifiable {
    public let id: String
    public let gmail: (any GmailClient)?
    public let calendar: (any CalendarClient)?
    let keepsLegacyIDs: Bool
    let gmailWrites: (any GmailWriteClient)?
    let calendarWrites: (any CalendarWriteClient)?

    public init(email: String, gmail: (any GmailClient)? = nil, calendar: (any CalendarClient)? = nil,
                keepsLegacyIDs: Bool = false, gmailWrites: (any GmailWriteClient)? = nil,
                calendarWrites: (any CalendarWriteClient)? = nil) {
        id = email
        self.gmail = gmail
        self.calendar = calendar
        self.keepsLegacyIDs = keepsLegacyIDs
        self.gmailWrites = gmailWrites ?? gmail as? any GmailWriteClient
        self.calendarWrites = calendarWrites ?? calendar as? any CalendarWriteClient
    }

    func item(_ draft: ItemDraft) -> ItemDraft {
        var item = draft
        if !keepsLegacyIDs { item.serviceID = "\(id)/\(draft.serviceID)" }
        item.details.append(ItemDetail(label: "Google account", value: id))
        item.subtitle = [draft.subtitle, id].compactMap { $0 }.joined(separator: " · ")
        if draft.service == .gmail, let url = draft.url, !keepsLegacyIDs,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.path = "/mail/u/\(id)/"
            item.url = components.url
        }
        return item
    }
}

public typealias GoogleAccountProvider = @Sendable () async throws -> [GoogleConnectorAccount]

public enum GoogleAccountError: LocalizedError {
    case unavailable(String)
    case choose([String])
    case wrongAccount(expected: String)
    case missingRefreshToken

    public var errorDescription: String? {
        switch self {
        case .unavailable(let email): "Google account \(email) is unavailable for this service."
        case .choose(let emails): "Choose one Google account: \(emails.joined(separator: ", "))."
        case .wrongAccount(let email): "Sign in as \(email) to reconnect this account."
        case .missingRefreshToken: "Google did not grant offline access. Reconnect this account to enable Workflows."
        }
    }
}

/// Each Google account has its own iCloud Keychain entry. The original slot stays readable by existing installs.
public actor GoogleAccounts {
    public struct Connection: Identifiable, Sendable {
        public let id: String
        public let email: String?
        public let clientID: String?
        public let scopes: Set<String>

        public var needsReconsent: Bool { !scopes.isSuperset(of: GmailOAuth.defaultScopes) }
    }

    private let service: String
    private let legacyClientID: String
    private let session: URLSession
    private var clients: [String: GmailOAuthClient] = [:]
    private static let legacyID = "oauth-tokens"

    public init(service: String = "com.tejaskale.zwei.gmail", legacyClientID: String, session: URLSession = .shared) {
        self.service = service
        self.legacyClientID = legacyClientID
        self.session = session
    }

    public func connections() async throws -> [Connection] {
        let ids = try KeychainGmailTokenStore.accountNames(service: service)
        var result: [Connection] = []
        for id in Set(ids).sorted() {
            if let tokens = try await store(id).load() {
                result.append(Connection(id: id, email: tokens.accountEmail ?? (id == Self.legacyID ? nil : id),
                                         clientID: tokens.clientID, scopes: tokens.grantedScopes))
            }
        }
        return result
    }

    public func resolveLegacyEmail() async {
        let legacy = store(Self.legacyID)
        guard let tokens = try? await legacy.load(), tokens.accountEmail == nil,
              let email = try? await gmail(Self.legacyID).accountEmail(),
              var current = try? await legacy.load(), current.accountEmail == nil else { return }
        current.accountEmail = email
        try? await legacy.save(current)
    }

    public func connect(url: URL, request: GmailOAuth.AuthorizationRequest, configuration: GmailOAuthConfiguration,
                        replacing connection: Connection? = nil) async throws {
        let temporary = GmailOAuthClient(configuration: configuration, tokenStore: InMemoryGmailTokenStore(),
                                        session: session)
        var tokens = try await temporary.handleCallback(url: url, matching: request)
        let email = try await HTTPGmailClient(oauth: temporary, session: session).accountEmail()
        if let expected = connection?.email, expected != email { throw GoogleAccountError.wrongAccount(expected: expected) }
        tokens.accountEmail = email
        let existing = try await connections().first { $0.email == email }
        let id = existing?.id ?? email
        if tokens.refreshToken == nil, let previous = try await store(id).load(),
           previous.accountEmail == email, previous.clientID == tokens.clientID {
            tokens.refreshToken = previous.refreshToken
        }
        guard tokens.refreshToken != nil else { throw GoogleAccountError.missingRefreshToken }
        try await store(id).save(tokens)
    }

    public func disconnect(_ id: String) async throws {
        try await client(id).disconnect()
        clients.removeValue(forKey: id)
    }

    public func connectorAccounts() async throws -> [GoogleConnectorAccount] {
        try await connections().map { connection in
            let oauth = client(connection.id)
            return GoogleConnectorAccount(
                email: connection.email ?? Self.legacyID,
                gmail: connection.scopes.contains(GmailOAuth.gmailReadOnlyScope)
                    || connection.scopes.contains(GmailOAuth.gmailModifyScope) ? gmail(connection.id) : nil,
                calendar: connection.scopes.contains(GmailOAuth.calendarEventsScope)
                    ? HTTPCalendarClient(oauth: oauth, session: session) : nil,
                keepsLegacyIDs: connection.id == Self.legacyID
            )
        }
    }

    private func gmail(_ id: String) -> HTTPGmailClient {
        HTTPGmailClient(oauth: client(id), session: session)
    }

    private func client(_ id: String) -> GmailOAuthClient {
        if let cached = clients[id] { return cached }
        let oauth = GmailOAuthClient(configuration: GmailOAuthConfiguration(clientID: legacyClientID),
                                   tokenStore: store(id), session: session)
        clients[id] = oauth
        return oauth
    }

    private func store(_ id: String) -> KeychainGmailTokenStore {
        KeychainGmailTokenStore(service: service, account: id)
    }
}
