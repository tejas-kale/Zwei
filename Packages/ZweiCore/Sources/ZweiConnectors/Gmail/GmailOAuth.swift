import CryptoKit
import Foundation
import ZweiDomain
import Security

/// Configuration for Google OAuth 2.0 with PKCE against a Personal-mode Google Cloud project.
public struct GmailOAuthConfiguration: Hashable, Sendable {
    public var clientID: String
    public var redirectURI: String
    public var scopes: [String]
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL

    public init(
        clientID: String,
        redirectURI: String? = nil,
        scopes: [String] = GmailOAuth.defaultScopes,
        authorizationEndpoint: URL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
        tokenEndpoint: URL = URL(string: "https://oauth2.googleapis.com/token")!
    ) {
        self.clientID = clientID
        self.redirectURI = redirectURI ?? Self.defaultRedirectURI(for: clientID)
        self.scopes = scopes
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
    }

    /// Space-delimited OAuth scope string for authorisation requests.
    public var scopeString: String {
        scopes.joined(separator: " ")
    }

    /// The custom URL scheme for `ASWebAuthenticationSession` (the reversed Google client ID).
    public var callbackScheme: String {
        URLComponents(string: redirectURI)?.scheme ?? Self.reversedClientID(for: clientID)
    }

    public static func defaultRedirectURI(for clientID: String) -> String {
        "\(reversedClientID(for: clientID)):/oauth2redirect/google"
    }

    private static func reversedClientID(for clientID: String) -> String {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".apps.googleusercontent.com"
        if trimmed.hasSuffix(suffix) {
            let prefix = trimmed.dropLast(suffix.count)
            return "com.googleusercontent.apps.\(prefix)"
        }
        return "com.googleusercontent.apps.\(trimmed)"
    }
}

/// RFC 7636 PKCE verifier and S256 challenge.
public struct GmailPKCE: Hashable, Sendable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let method = "S256"

    public init(codeVerifier: String = GmailOAuth.randomURLSafeString(byteCount: 32)) {
        self.codeVerifier = codeVerifier
        let digest = SHA256.hash(data: Data(codeVerifier.utf8))
        self.codeChallenge = GmailOAuth.base64URLEncode(Data(digest))
    }
}

/// Pure OAuth 2.0 + PKCE helpers for Google (Gmail and Calendar) with parameterised scopes.
public enum GmailOAuth {
    /// Read-only Gmail scope.
    public static let gmailReadOnlyScope = "https://www.googleapis.com/auth/gmail.readonly"
    /// Backwards-compatible alias for ``gmailReadOnlyScope``.
    public static let readOnlyScope = gmailReadOnlyScope
    /// Gmail modify scope (archive, mark read/unread, labels).
    public static let gmailModifyScope = "https://www.googleapis.com/auth/gmail.modify"
    /// Gmail send scope (sending email).
    public static let gmailSendScope = "https://www.googleapis.com/auth/gmail.send"
    /// Google Calendar events scope (shared through the Personal-mode Google Cloud project).
    public static let calendarEventsScope = "https://www.googleapis.com/auth/calendar.events"
    /// Default scopes requested when connecting Google: Gmail read/modify/send plus Calendar events.
    public static let defaultScopes: [String] = [
        gmailReadOnlyScope,
        gmailModifyScope,
        gmailSendScope,
        calendarEventsScope,
    ]

    public struct AuthorizationRequest: Hashable, Sendable {
        public let url: URL
        public let state: String
        public let pkce: GmailPKCE
        public let scopes: [String]
    }

    /// Builds an OAuth 2.0 + PKCE authorisation URL requesting `scopes` (defaulting to `configuration.scopes`) and
    /// offline access.
    public static func makeAuthorizationRequest(
        configuration: GmailOAuthConfiguration,
        scopes: [String]? = nil,
        pkce: GmailPKCE = GmailPKCE(),
        state: String = randomURLSafeString(byteCount: 16),
        chooseAccount: Bool = false,
        loginHint: String? = nil
    ) -> AuthorizationRequest {
        let requestedScopes = scopes ?? configuration.scopes
        var components = URLComponents(url: configuration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: requestedScopes.joined(separator: " ")),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: chooseAccount ? "select_account consent" : "consent"),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: pkce.method),
            URLQueryItem(name: "state", value: state),
        ]
        if let loginHint { components.queryItems?.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        return AuthorizationRequest(url: components.url!, state: state, pkce: pkce, scopes: requestedScopes)
    }

    /// Validates an OAuth redirect callback URL against `expectedState` and extracts the authorisation code.
    public static func authorizationCode(from callbackURL: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw GmailError.missingAuthorizationCode
        }
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        if let error = items["error"], !error.isEmpty {
            if error == "access_denied" { throw GmailError.authorizationCancelled }
            throw GmailError.authorizationFailed(error)
        }
        guard items["state"] == expectedState else { throw GmailError.stateMismatch }
        guard let code = items["code"], !code.isEmpty else { throw GmailError.missingAuthorizationCode }
        return code
    }

    public static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Gmail OAuth tokens. Kept only in the Keychain (synced via iCloud Keychain); never stored in chats or logs.
public struct GmailTokens: Hashable, Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String
    /// Public OAuth 2.0 client ID stored alongside tokens so iCloud Keychain-synced devices can refresh tokens
    /// without re-entering the client ID in Settings.
    public var clientID: String?
    public var accountEmail: String?

    public init(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scope: String = GmailOAuth.readOnlyScope,
        clientID: String? = nil,
        accountEmail: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
        self.clientID = clientID
        self.accountEmail = accountEmail
    }

    /// Whether the access token is expired or within `leeway` seconds of expiring.
    public func isExpired(at now: Date = Date(), leeway: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leeway) >= expiresAt
    }

    /// Individual scopes parsed from the space-delimited ``scope`` string.
    public var grantedScopes: Set<String> {
        Set(scope.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    /// Whether every scope in `required` has been granted.
    public func hasScopes(_ required: [String]) -> Bool {
        let granted = grantedScopes
        return required.allSatisfy { granted.contains($0) }
    }

    /// Any scopes from `required` that are missing from ``grantedScopes``, preserving order.
    public func missingScopes(from required: [String]) -> [String] {
        let granted = grantedScopes
        return required.filter { !granted.contains($0) }
    }
}

/// Persistence for Gmail OAuth tokens.
public protocol GmailTokenStore: Sendable {
    func load() async throws -> GmailTokens?
    func save(_ tokens: GmailTokens) async throws
    func delete() async throws
}

/// In-memory token store for tests and previews.
public actor InMemoryGmailTokenStore: GmailTokenStore {
    private var tokens: GmailTokens?

    public init(tokens: GmailTokens? = nil) {
        self.tokens = tokens
    }

    public func load() async throws -> GmailTokens? { tokens }
    public func save(_ tokens: GmailTokens) async throws { self.tokens = tokens }
    public func delete() async throws { tokens = nil }
}

/// Stores Gmail OAuth tokens in the Apple Keychain, synchronised through iCloud Keychain.
public struct KeychainGmailTokenStore: GmailTokenStore, Sendable {
    public let service: String
    public let account: String
    public let synchronizable: Bool

    public init(
        service: String = "com.tejaskale.zwei.gmail",
        account: String = "oauth-tokens",
        synchronizable: Bool = true
    ) {
        self.service = service
        self.account = account
        self.synchronizable = synchronizable
    }

    public func load() async throws -> GmailTokens? {
        var query = baseQuery()
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw GmailError.keychainError(status)
        }
        return try JSONDecoder().decode(GmailTokens.self, from: data)
    }

    public func save(_ tokens: GmailTokens) async throws {
        let data = try JSONEncoder().encode(tokens)
        var query = baseQuery()
        query[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw GmailError.keychainError(update) }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let retry = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard retry == errSecSuccess else { throw GmailError.keychainError(retry) }
        } else if status != errSecSuccess {
            throw GmailError.keychainError(status)
        }
    }

    public func delete() async throws {
        var query = baseQuery()
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GmailError.keychainError(status)
        }
    }

    static func accountNames(service: String) throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw GmailError.keychainError(status) }
        return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

/// Manages Gmail OAuth token exchange, automatic refresh and disconnect.
public actor GmailOAuthClient {
    private var configuration: GmailOAuthConfiguration
    private let tokenStore: any GmailTokenStore
    private let session: URLSession

    public init(
        configuration: GmailOAuthConfiguration,
        tokenStore: any GmailTokenStore,
        session: URLSession = .shared
    ) {
        self.configuration = configuration
        self.tokenStore = tokenStore
        self.session = session
    }

    public func updateConfiguration(_ configuration: GmailOAuthConfiguration) {
        self.configuration = configuration
    }

    public func currentConfiguration() -> GmailOAuthConfiguration { configuration }

    public func isConnected() async throws -> Bool {
        try await tokenStore.load() != nil
    }

    /// Stored client ID if one was synced alongside the tokens in the Keychain.
    public func storedClientID() async throws -> String? {
        try await tokenStore.load()?.clientID
    }

    /// Any configured scopes missing from the stored tokens (or all configured scopes when not connected).
    public func missingScopes() async throws -> [String] {
        guard let tokens = try await tokenStore.load() else { return configuration.scopes }
        return tokens.missingScopes(from: configuration.scopes)
    }

    /// Whether the user is already connected (e.g. Gmail-only) and needs a one-off re-consent to grant newly added
    /// scopes such as Google Calendar.
    public func needsReconsent() async throws -> Bool {
        guard let tokens = try await tokenStore.load() else { return false }
        return !tokens.hasScopes(configuration.scopes)
    }

    /// Whether the stored tokens include `scope`.
    public func hasScope(_ scope: String) async throws -> Bool {
        guard let tokens = try await tokenStore.load() else { return false }
        return tokens.grantedScopes.contains(scope)
    }

    /// Exchanges the authorisation code from `url` for tokens and saves them in the token store.
    public func handleCallback(
        url: URL,
        matching request: GmailOAuth.AuthorizationRequest,
        now: Date = Date()
    ) async throws -> GmailTokens {
        let code = try GmailOAuth.authorizationCode(from: url, expectedState: request.state)
        let body = Self.formEncode([
            ("client_id", configuration.clientID),
            ("code", code),
            ("code_verifier", request.pkce.codeVerifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", configuration.redirectURI),
        ])
        let (data, status) = try await postForm(body, to: configuration.tokenEndpoint)
        guard (200..<300).contains(status) else { throw GmailError.tokenExchangeFailed(status) }
        let payload = try JSONDecoder().decode(TokenResponse.self, from: data)
        let trimmedClientID = configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackScope = request.scopes.isEmpty ? configuration.scopeString : request.scopes.joined(separator: " ")
        let tokens = GmailTokens(
            accessToken: payload.accessToken,
            refreshToken: payload.refreshToken,
            expiresAt: now.addingTimeInterval(TimeInterval(payload.expiresIn ?? 3600)),
            scope: payload.scope ?? fallbackScope,
            clientID: trimmedClientID.isEmpty ? nil : trimmedClientID)
        try await tokenStore.save(tokens)
        return tokens
    }

    /// Returns a valid access token, refreshing automatically when the stored one is expired.
    public func validAccessToken(now: Date = Date()) async throws -> String {
        try await validAccessToken(requiring: nil, now: now)
    }

    /// Returns a valid access token that carries `requiredScope`, refreshing automatically when expired.
    /// Throws ``GmailError/missingScope(_:)`` if the user has not yet consented to `requiredScope`.
    public func validAccessToken(requiring requiredScope: String?, now: Date = Date()) async throws -> String {
        guard let tokens = try await tokenStore.load() else { throw GmailError.notConnected }
        if let requiredScope, !tokens.grantedScopes.contains(requiredScope) {
            throw GmailError.missingScope(requiredScope)
        }
        if !tokens.isExpired(at: now) { return tokens.accessToken }
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw GmailError.sessionExpired
        }
        let configuredClientID = configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveClientID =
            tokens.clientID ?? configuredClientID
        let body = Self.formEncode([
            ("client_id", effectiveClientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
        ])
        let (data, status) = try await postForm(body, to: configuration.tokenEndpoint)
        guard (200..<300).contains(status) else { throw GmailError.tokenRefreshFailed(status) }
        let payload = try JSONDecoder().decode(TokenResponse.self, from: data)
        let refreshed = GmailTokens(
            accessToken: payload.accessToken,
            refreshToken: payload.refreshToken ?? refreshToken,
            expiresAt: now.addingTimeInterval(TimeInterval(payload.expiresIn ?? 3600)),
            scope: payload.scope ?? tokens.scope,
            clientID: effectiveClientID.isEmpty ? nil : effectiveClientID,
            accountEmail: tokens.accountEmail)
        guard let current = try await tokenStore.load() else { throw GmailError.notConnected }
        if current == tokens {
            try await tokenStore.save(refreshed)
        } else {
            // A reconnect or a refresh finished while this request was in flight.
            return try await validAccessToken(requiring: requiredScope, now: now)
        }
        if let requiredScope, !refreshed.grantedScopes.contains(requiredScope) {
            throw GmailError.missingScope(requiredScope)
        }
        return refreshed.accessToken
    }

    /// Removes stored Gmail tokens from the Keychain.
    public func disconnect() async throws {
        try await tokenStore.delete()
    }

    // MARK: Helpers

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private func postForm(_ body: String, to url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    private static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=/?")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}
