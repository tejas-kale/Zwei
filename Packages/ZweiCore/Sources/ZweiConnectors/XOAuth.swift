import CryptoKit
import Foundation
import ZweiDomain
import Security
import Synchronization

/// HTTP transport seam for X OAuth and X API calls. Defaults to `URLSession.shared` in production.
public typealias XHTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public func defaultXHTTPTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
        throw XOAuthError.invalidResponse
    }
    return (data, http)
}

/// Configuration for X OAuth 2.0 with PKCE.
///
/// The client ID is a public PKCE identifier (not a secret); tokens live only in the Keychain.
public struct XOAuthConfiguration: Sendable, Hashable {
    public var clientID: String
    public var redirectURI: URL
    public var scopes: [String]

    public init(clientID: String, redirectURI: URL, scopes: [String] = XOAuth.defaultScopes) {
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.scopes = scopes
    }
}

/// An in-flight OAuth 2.0 PKCE authorisation request for X.
public struct XOAuthAuthorizationRequest: Sendable, Hashable {
    public let authorizationURL: URL
    public let state: String
    public let codeVerifier: String

    public init(authorizationURL: URL, state: String, codeVerifier: String) {
        self.authorizationURL = authorizationURL
        self.state = state
        self.codeVerifier = codeVerifier
    }
}

/// OAuth 2.0 tokens for X. Stored only in the Keychain (or in-memory in tests).
public struct XTokens: Codable, Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String?
    /// Public OAuth 2.0 client ID stored alongside tokens so iCloud Keychain-synced devices can refresh tokens
    /// without re-entering the client ID in Settings.
    public var clientID: String?

    public init(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scope: String? = nil,
        clientID: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
        self.clientID = clientID
    }

    /// Whether the access token is expired or within a 60-second safety margin.
    public func isExpired(at now: Date = Date()) -> Bool {
        expiresAt <= now.addingTimeInterval(60)
    }
}

/// Port for persisting X OAuth tokens. In production, backed by the iCloud-synced Keychain only.
public protocol XTokenStore: Sendable {
    func load() async throws -> XTokens?
    func save(_ tokens: XTokens) async throws
    func delete() async throws
}

/// Ephemeral in-memory token store for tests.
public final class InMemoryXTokenStore: XTokenStore, Sendable {
    private let tokens = Mutex<XTokens?>(nil)

    public init(initial: XTokens? = nil) {
        tokens.withLock { $0 = initial }
    }

    public func load() async throws -> XTokens? {
        tokens.withLock { $0 }
    }

    public func save(_ tokens: XTokens) async throws {
        self.tokens.withLock { $0 = tokens }
    }

    public func delete() async throws {
        tokens.withLock { $0 = nil }
    }
}

/// Keychain-backed token store synced through iCloud Keychain.
///
/// Tokens are kept only in the data-protection Keychain (`kSecAttrSynchronizable = true`,
/// `kSecAttrAccessibleAfterFirstUnlock`) and never written to the chat store, UserDefaults or logs.
public struct KeychainXTokenStore: XTokenStore, Sendable {
    public static let defaultService = "com.tejaskale.zwei.x"
    public static let defaultAccount = "oauth2-tokens"

    public let service: String
    public let account: String

    public init(service: String = Self.defaultService, account: String = Self.defaultAccount) {
        self.service = service
        self.account = account
    }

    public func load() async throws -> XTokens? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw XOAuthError.keychainError(status)
        }
        return try JSONDecoder().decode(XTokens.self, from: data)
    }

    public func save(_ tokens: XTokens) async throws {
        let data = try JSONEncoder().encode(tokens)
        let query = baseQuery()
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw XOAuthError.keychainError(updateStatus)
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw XOAuthError.keychainError(addStatus)
        }
    }

    public func delete() async throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw XOAuthError.keychainError(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
        ]
    }
}

public enum XOAuthError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case missingClientID
    case stateMismatch
    case missingAuthorizationCode
    case authorizationDenied(String)
    case missingRefreshToken
    case invalidResponse
    case httpError(statusCode: Int, detail: String)
    case keychainError(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "X is not connected."
        case .missingClientID:
            "X token expired and cannot refresh because the X Client ID has not synced to this device yet. Open Zwei on your Mac or reconnect X in Settings."
        case .stateMismatch:
            "X OAuth state mismatch."
        case .missingAuthorizationCode:
            "Missing X authorization code."
        case .authorizationDenied(let detail):
            "X authorization denied: \(detail)"
        case .missingRefreshToken:
            "X session expired with no refresh token. Reconnect X in Settings."
        case .invalidResponse:
            "Invalid response from X."
        case .httpError(let statusCode, let detail):
            detail.isEmpty ? "X OAuth HTTP \(statusCode)" : "X OAuth HTTP \(statusCode): \(detail)"
        case .keychainError(let status):
            "X Keychain error (\(status))."
        }
    }
}

/// X OAuth 2.0 with PKCE, supporting read and write scopes.
public struct XOAuth: Sendable {
    /// Read-only scopes for X.
    public static let readOnlyScopes: [String] = [
        "tweet.read",
        "users.read",
        "bookmark.read",
        "list.read",
        "offline.access",
    ]

    /// Write scopes for X (posting and bookmarking).
    public static let writeScopes: [String] = [
        "tweet.write",
        "bookmark.write",
    ]

    /// Default scopes requested when connecting X: read-only plus write scopes.
    public static let defaultScopes: [String] = readOnlyScopes + writeScopes

    public static let authorizeEndpoint = URL(string: "https://x.com/i/oauth2/authorize")!
    public static let tokenEndpoint = URL(string: "https://api.x.com/2/oauth2/token")!
    public static let revokeEndpoint = URL(string: "https://api.x.com/2/oauth2/revoke")!

    public let configuration: XOAuthConfiguration
    public let tokenStore: any XTokenStore
    private let transport: XHTTPTransport

    public init(
        configuration: XOAuthConfiguration,
        tokenStore: any XTokenStore = InMemoryXTokenStore(),
        transport: @escaping XHTTPTransport = defaultXHTTPTransport
    ) {
        self.configuration = configuration
        self.tokenStore = tokenStore
        self.transport = transport
    }

    /// Whether X tokens are currently stored.
    public func isConnected() async throws -> Bool {
        try await tokenStore.load() != nil
    }

    /// Creates a fresh PKCE authorisation request with random state and S256 code challenge.
    public func beginAuthorization(scopes: [String]? = nil) -> XOAuthAuthorizationRequest {
        let requestedScopes = scopes ?? configuration.scopes
        let state = Self.randomURLSafeString(byteCount: 24)
        let codeVerifier = Self.randomURLSafeString(byteCount: 32)
        let codeChallenge = Self.base64URL(Data(SHA256.hash(data: Data(codeVerifier.utf8))))

        var components = URLComponents(url: Self.authorizeEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: requestedScopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return XOAuthAuthorizationRequest(
            authorizationURL: components.url!,
            state: state,
            codeVerifier: codeVerifier
        )
    }

    /// Verifies the callback state, exchanges the authorisation code for tokens, and stores them in `tokenStore`.
    @discardableResult
    public func completeAuthorization(
        callbackURL: URL,
        request: XOAuthAuthorizationRequest
    ) async throws -> XTokens {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw XOAuthError.missingAuthorizationCode
        }
        let params = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        if let error = params["error"], !error.isEmpty {
            let description = params["error_description"] ?? error
            throw XOAuthError.authorizationDenied(description)
        }
        guard params["state"] == request.state else {
            throw XOAuthError.stateMismatch
        }
        guard let code = params["code"], !code.isEmpty else {
            throw XOAuthError.missingAuthorizationCode
        }

        let tokens = try await requestTokens(
            form: [
                ("grant_type", "authorization_code"),
                ("code", code),
                ("client_id", configuration.clientID),
                ("redirect_uri", configuration.redirectURI.absoluteString),
                ("code_verifier", request.codeVerifier),
            ],
            clientID: configuration.clientID
        )
        try await tokenStore.save(tokens)
        return tokens
    }

    /// Returns a valid access token, refreshing with the stored refresh token if expired.
    public func validAccessToken(now: Date = Date()) async throws -> String {
        guard let stored = try await tokenStore.load() else {
            throw XOAuthError.notConnected
        }
        if !stored.isExpired(at: now) {
            return stored.accessToken
        }
        guard let refreshToken = stored.refreshToken, !refreshToken.isEmpty else {
            throw XOAuthError.missingRefreshToken
        }
        let clientID = effectiveClientID(stored: stored)
        guard !clientID.isEmpty else {
            throw XOAuthError.missingClientID
        }
        let refreshed = try await requestTokens(
            form: [
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
                ("client_id", clientID),
            ],
            fallbackRefreshToken: refreshToken,
            clientID: clientID,
            now: now
        )
        try await tokenStore.save(refreshed)
        return refreshed.accessToken
    }

    /// Disconnects X: removes tokens from the Keychain and makes a best-effort remote revocation.
    public func disconnect() async throws {
        let existing = try await tokenStore.load()
        try await tokenStore.delete()
        guard let token = existing?.refreshToken ?? existing?.accessToken else { return }
        let clientID = effectiveClientID(stored: existing)
        guard !clientID.isEmpty else { return }
        var request = URLRequest(url: Self.revokeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode([
            ("token", token),
            ("client_id", clientID),
        ])
        _ = try? await transport(request)
    }

    private func effectiveClientID(stored: XTokens?) -> String {
        let configured = configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { return configured }
        return (stored?.clientID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func requestTokens(
        form: [(String, String)],
        fallbackRefreshToken: String? = nil,
        clientID: String? = nil,
        now: Date = Date()
    ) async throws -> XTokens {
        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(form)

        let (data, response) = try await transport(request)
        guard (200 ..< 300).contains(response.statusCode) else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw XOAuthError.httpError(statusCode: response.statusCode, detail: detail)
        }
        let payload = try JSONDecoder().decode(TokenResponse.self, from: data)
        let trimmedClientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return XTokens(
            accessToken: payload.accessToken,
            refreshToken: payload.refreshToken ?? fallbackRefreshToken,
            expiresAt: now.addingTimeInterval(TimeInterval(payload.expiresIn ?? 7200)),
            scope: payload.scope,
            clientID: trimmedClientID?.isEmpty == false ? trimmedClientID : nil
        )
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int?
        let scope: String?

        private enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private static func formEncode(_ pairs: [(String, String)]) -> Data {
        var components = URLComponents()
        components.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
