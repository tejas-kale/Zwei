import CryptoKit
import Foundation
import ZweiDomain
import Security

/// Configuration for Google OAuth 2.0 with PKCE against a Personal-mode Google Cloud project.
public struct GmailOAuthConfiguration: Hashable, Sendable {
    public var clientID: String
    public var redirectURI: String
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL

    public init(
        clientID: String,
        redirectURI: String? = nil,
        authorizationEndpoint: URL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
        tokenEndpoint: URL = URL(string: "https://oauth2.googleapis.com/token")!
    ) {
        self.clientID = clientID
        self.redirectURI = redirectURI ?? Self.defaultRedirectURI(for: clientID)
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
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

/// Pure OAuth 2.0 + PKCE helpers for Gmail. Always requests `gmail.readonly` only.
public enum GmailOAuth {
    /// The only OAuth scope Zwei ever requests for Gmail.
    public static let readOnlyScope = "https://www.googleapis.com/auth/gmail.readonly"

    public struct AuthorizationRequest: Hashable, Sendable {
        public let url: URL
        public let state: String
        public let pkce: GmailPKCE
    }

    /// Builds an OAuth 2.0 + PKCE authorisation URL requesting only `gmail.readonly` and offline access.
    public static func makeAuthorizationRequest(
        configuration: GmailOAuthConfiguration,
        pkce: GmailPKCE = GmailPKCE(),
        state: String = randomURLSafeString(byteCount: 16)
    ) -> AuthorizationRequest {
        var components = URLComponents(url: configuration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: readOnlyScope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: pkce.method),
            URLQueryItem(name: "state", value: state),
        ]
        return AuthorizationRequest(url: components.url!, state: state, pkce: pkce)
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

    public init(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scope: String = GmailOAuth.readOnlyScope,
        clientID: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
        self.clientID = clientID
    }

    /// Whether the access token is expired or within `leeway` seconds of expiring.
    public func isExpired(at now: Date = Date(), leeway: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leeway) >= expiresAt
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
        try await delete()
        var attributes = baseQuery()
        attributes[kSecValueData as String] = data
        attributes[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw GmailError.keychainError(status) }
    }

    public func delete() async throws {
        var query = baseQuery()
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GmailError.keychainError(status)
        }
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
        let tokens = GmailTokens(
            accessToken: payload.accessToken,
            refreshToken: payload.refreshToken,
            expiresAt: now.addingTimeInterval(TimeInterval(payload.expiresIn ?? 3600)),
            scope: payload.scope ?? GmailOAuth.readOnlyScope,
            clientID: trimmedClientID.isEmpty ? nil : trimmedClientID)
        try await tokenStore.save(tokens)
        return tokens
    }

    /// Returns a valid access token, refreshing automatically when the stored one is expired.
    public func validAccessToken(now: Date = Date()) async throws -> String {
        guard let tokens = try await tokenStore.load() else { throw GmailError.notConnected }
        if !tokens.isExpired(at: now) { return tokens.accessToken }
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw GmailError.sessionExpired
        }
        let configuredClientID = configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveClientID =
            configuredClientID.isEmpty
            ? (tokens.clientID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : configuredClientID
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
            clientID: effectiveClientID.isEmpty ? nil : effectiveClientID)
        try await tokenStore.save(refreshed)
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
