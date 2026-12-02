import CryptoKit
import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

/// Google OAuth 2.0 with PKCE: parameterised scopes (Gmail + Calendar), one-off re-consent, token exchange,
/// automatic refresh and clean disconnect.
@Suite struct GmailOAuthTests {
    static let clientID = "1234567890-abcdef.apps.googleusercontent.com"

    @Test func authorizationRequestUsesPKCEAndDefaultScopes() throws {
        let config = GmailOAuthConfiguration(clientID: Self.clientID)
        let request = GmailOAuth.makeAuthorizationRequest(configuration: config)

        let components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })

        #expect(components.scheme == "https")
        #expect(components.host == "accounts.google.com")
        #expect(components.path == "/o/oauth2/v2/auth")
        #expect(items["client_id"] == Self.clientID)
        #expect(items["redirect_uri"] == "com.googleusercontent.apps.1234567890-abcdef:/oauth2redirect/google")
        #expect(items["response_type"] == "code")
        #expect(items["access_type"] == "offline")
        #expect(items["prompt"] == "consent")
        // Default scopes include Gmail read/modify/send and Google Calendar events.
        let requestedScopes = Set((items["scope"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        #expect(requestedScopes == Set(GmailOAuth.defaultScopes))
        #expect(GmailOAuth.readOnlyScope == "https://www.googleapis.com/auth/gmail.readonly")
        #expect(GmailOAuth.gmailModifyScope == "https://www.googleapis.com/auth/gmail.modify")
        #expect(GmailOAuth.gmailSendScope == "https://www.googleapis.com/auth/gmail.send")
        #expect(GmailOAuth.calendarEventsScope == "https://www.googleapis.com/auth/calendar.events")
        #expect(request.scopes == GmailOAuth.defaultScopes)
        // PKCE S256 challenge matches SHA-256 of the code verifier.
        #expect(items["code_challenge_method"] == "S256")
        #expect(!request.pkce.codeVerifier.isEmpty)
        let expectedChallenge = Data(SHA256.hash(data: Data(request.pkce.codeVerifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(items["code_challenge"] == expectedChallenge)
        #expect(items["state"] == request.state)
        #expect(!request.state.isEmpty)
    }

    @Test func authorizationRequestHonoursCustomParameterisedScopes() throws {
        let customScopes = [GmailOAuth.gmailReadOnlyScope]
        let config = GmailOAuthConfiguration(clientID: Self.clientID, scopes: customScopes)
        let request = GmailOAuth.makeAuthorizationRequest(configuration: config)

        let components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["scope"] == GmailOAuth.gmailReadOnlyScope)
        #expect(request.scopes == customScopes)

        // Per-request override also works without mutating the configuration.
        let overrideScopes = [GmailOAuth.gmailReadOnlyScope, GmailOAuth.calendarEventsScope]
        let overrideRequest = GmailOAuth.makeAuthorizationRequest(configuration: config, scopes: overrideScopes)
        let overrideComponents = try #require(URLComponents(url: overrideRequest.url, resolvingAgainstBaseURL: false))
        let overrideItems = Dictionary(
            uniqueKeysWithValues: (overrideComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(overrideItems["scope"] == overrideScopes.joined(separator: " "))
        #expect(overrideRequest.scopes == overrideScopes)
    }

    @Test func existingGmailOnlyUserNeedsOneOffReconsentForCalendar() async throws {
        let mock = MockOAuthServer()
        let combinedScope = GmailOAuth.defaultScopes.joined(separator: " ")
        mock.enqueue(
            status: 200,
            json: [
                "access_token": "ya29.reconsented",
                "refresh_token": "1//reconsented-refresh",
                "expires_in": 3600,
                "scope": combinedScope,
                "token_type": "Bearer",
            ])

        // Existing user connected before Calendar was added: only has gmail.readonly.
        let store = InMemoryGmailTokenStore(
            tokens: GmailTokens(
                accessToken: "ya29.gmail-only",
                refreshToken: "1//old-refresh",
                expiresAt: Date().addingTimeInterval(3600),
                scope: GmailOAuth.gmailReadOnlyScope,
                clientID: Self.clientID))
        let config = GmailOAuthConfiguration(clientID: Self.clientID)
        let client = GmailOAuthClient(configuration: config, tokenStore: store, session: mock.session)

        #expect(try await client.isConnected())
        #expect(try await client.needsReconsent())
        #expect(try await client.missingScopes() == [
            GmailOAuth.gmailModifyScope, GmailOAuth.gmailSendScope, GmailOAuth.calendarEventsScope,
        ])
        #expect(try await client.hasScope(GmailOAuth.gmailReadOnlyScope))
        #expect(try await !client.hasScope(GmailOAuth.calendarEventsScope))

        // Gmail token still works, while requesting the missing Calendar scope fails with missingScope.
        #expect(try await client.validAccessToken() == "ya29.gmail-only")
        await #expect(throws: GmailError.missingScope(GmailOAuth.calendarEventsScope)) {
            _ = try await client.validAccessToken(requiring: GmailOAuth.calendarEventsScope)
        }

        // One-off re-consent completes and stores the combined scope.
        let authRequest = GmailOAuth.makeAuthorizationRequest(configuration: config)
        let callback = try #require(
            URL(string: "\(config.redirectURI)?code=reconsent-code&state=\(authRequest.state)"))
        let refreshed = try await client.handleCallback(url: callback, matching: authRequest)

        #expect(refreshed.hasScopes(GmailOAuth.defaultScopes))
        #expect(try await !client.needsReconsent())
        #expect(try await client.missingScopes().isEmpty)
        #expect(try await client.hasScope(GmailOAuth.calendarEventsScope))
        #expect(try await client.validAccessToken(requiring: GmailOAuth.calendarEventsScope) == "ya29.reconsented")
    }

    @Test func callbackExchangeStoresTokensAndDisconnectRemovesThem() async throws {
        let mock = MockOAuthServer()
        mock.enqueue(
            status: 200,
            json: [
                "access_token": "ya29.initial-token",
                "refresh_token": "1//refresh-token-abc",
                "expires_in": 3600,
                "scope": "https://www.googleapis.com/auth/gmail.readonly",
                "token_type": "Bearer",
            ])
        let store = InMemoryGmailTokenStore()
        let config = GmailOAuthConfiguration(clientID: Self.clientID)
        let client = GmailOAuthClient(configuration: config, tokenStore: store, session: mock.session)

        #expect(try await !client.isConnected())

        let authRequest = GmailOAuth.makeAuthorizationRequest(configuration: config)
        let callback = try #require(
            URL(string: "\(config.redirectURI)?code=auth-code-42&state=\(authRequest.state)"))

        let tokens = try await client.handleCallback(url: callback, matching: authRequest)
        #expect(tokens.accessToken == "ya29.initial-token")
        #expect(tokens.refreshToken == "1//refresh-token-abc")
        #expect(tokens.scope == GmailOAuth.readOnlyScope)
        #expect(try await client.isConnected())
        #expect(try await store.load() == tokens)

        let body = try #require(mock.recordedBodies.first)
        #expect(body.contains("grant_type=authorization_code"))
        #expect(body.contains("code=auth-code-42"))
        #expect(body.contains("code_verifier=\(authRequest.pkce.codeVerifier)"))

        try await client.disconnect()
        #expect(try await !client.isConnected())
        #expect(try await store.load() == nil)
    }

    @Test func expiredTokenRefreshesAutomaticallyWithoutReSigningIn() async throws {
        let mock = MockOAuthServer()
        mock.enqueue(
            status: 200,
            json: [
                "access_token": "ya29.refreshed-token",
                "expires_in": 3600,
                "scope": "https://www.googleapis.com/auth/gmail.readonly",
                "token_type": "Bearer",
            ])
        let store = InMemoryGmailTokenStore()
        let expired = GmailTokens(
            accessToken: "ya29.old-expired",
            refreshToken: "1//keep-this-refresh",
            expiresAt: Date().addingTimeInterval(-120),
            scope: GmailOAuth.readOnlyScope)
        try await store.save(expired)

        let config = GmailOAuthConfiguration(clientID: Self.clientID)
        let client = GmailOAuthClient(configuration: config, tokenStore: store, session: mock.session)

        let accessToken = try await client.validAccessToken()
        #expect(accessToken == "ya29.refreshed-token")

        let stored = try #require(try await store.load())
        #expect(stored.accessToken == "ya29.refreshed-token")
        // Google omits refresh_token on refresh responses; the original refresh token must be preserved.
        #expect(stored.refreshToken == "1//keep-this-refresh")

        let body = try #require(mock.recordedBodies.first)
        #expect(body.contains("grant_type=refresh_token"))
        #expect(body.contains("refresh_token=1%2F%2Fkeep-this-refresh") || body.contains("refresh_token=1//keep-this-refresh"))
    }

    @Test func callbackWithMismatchedStateIsRejected() async throws {
        let store = InMemoryGmailTokenStore()
        let config = GmailOAuthConfiguration(clientID: Self.clientID)
        let client = GmailOAuthClient(configuration: config, tokenStore: store)
        let authRequest = GmailOAuth.makeAuthorizationRequest(configuration: config)
        let callback = try #require(URL(string: "\(config.redirectURI)?code=abc&state=wrong-state"))

        await #expect(throws: GmailError.stateMismatch) {
            _ = try await client.handleCallback(url: callback, matching: authRequest)
        }
        #expect(try await store.load() == nil)
    }

    @Test func syncedTokenRefreshesWithoutLocalClientID() async throws {
        let mock = MockOAuthServer()
        mock.enqueue(
            status: 200,
            json: [
                "access_token": "ya29.synced-fresh",
                "expires_in": 3600,
                "scope": "https://www.googleapis.com/auth/gmail.readonly",
                "token_type": "Bearer",
            ])
        let store = InMemoryGmailTokenStore()
        try await store.save(
            GmailTokens(
                accessToken: "ya29.synced-expired",
                refreshToken: "1//synced-refresh",
                expiresAt: Date().addingTimeInterval(-120),
                scope: GmailOAuth.readOnlyScope,
                clientID: Self.clientID))

        let companionConfig = GmailOAuthConfiguration(clientID: "")
        let client = GmailOAuthClient(configuration: companionConfig, tokenStore: store, session: mock.session)

        let token = try await client.validAccessToken()
        #expect(token == "ya29.synced-fresh")
        #expect(try await store.load()?.clientID == Self.clientID)

        let body = try #require(mock.recordedBodies.first)
        #expect(body.contains("client_id=\(Self.clientID)"))
    }
}

/// Minimal URLProtocol mock for OAuth token endpoint tests.
final class MockOAuthServer: Sendable {
    let id = UUID().uuidString
    private let state = Mutex<State>(State())

    private struct State {
        var responses: [(Int, Data)] = []
        var bodies: [String] = []
    }

    func enqueue(status: Int, json: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        state.withLock { $0.responses.append((status, data)) }
    }

    var recordedBodies: [String] { state.withLock { $0.bodies } }

    var session: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockOAuthProtocol.self]
        MockOAuthProtocol.register(self)
        cfg.httpAdditionalHeaders = [MockOAuthProtocol.header: id]
        return URLSession(configuration: cfg)
    }

    fileprivate func handle(body: String) -> (Int, Data) {
        state.withLock { s in
            s.bodies.append(body)
            return s.responses.isEmpty ? (500, Data()) : s.responses.removeFirst()
        }
    }
}

final class MockOAuthProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Zwei-Mock-OAuth"
    private static let servers = Mutex<[String: WeakBox]>([:])

    private struct WeakBox: @unchecked Sendable { weak var server: MockOAuthServer? }

    static func register(_ server: MockOAuthServer) {
        servers.withLock { $0[server.id] = WeakBox(server: server) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        let server = Self.servers.withLock { $0[id]?.server }
        let bodyData = Self.readBody(of: request)
        let bodyText = String(decoding: bodyData, as: UTF8.self)
        let (status, data) = server?.handle(body: bodyText) ?? (500, Data())
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        var data = Data()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
