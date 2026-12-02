import CryptoKit
import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct XOAuthTests {
    static let config = XOAuthConfiguration(
        clientID: "test-x-client-id",
        redirectURI: URL(string: "zwei://oauth/x")!
    )

    @Test func authorizationRequestUsesPKCEAndIncludesWriteScopesByDefault() throws {
        let oauth = XOAuth(configuration: Self.config)
        let first = oauth.beginAuthorization()
        let second = oauth.beginAuthorization()

        #expect(first.state != second.state)
        #expect(first.codeVerifier != second.codeVerifier)
        #expect(first.codeVerifier.count >= 43)
        #expect(first.codeVerifier.count <= 128)

        let components = try #require(URLComponents(url: first.authorizationURL, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "x.com")
        #expect(components.path == "/i/oauth2/authorize")

        let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(params["response_type"] == "code")
        #expect(params["client_id"] == "test-x-client-id")
        #expect(params["redirect_uri"] == "zwei://oauth/x")
        #expect(params["state"] == first.state)
        #expect(params["code_challenge_method"] == "S256")

        // Independently compute expected S256 PKCE challenge.
        let digest = SHA256.hash(data: Data(first.codeVerifier.utf8))
        let expectedChallenge = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(params["code_challenge"] == expectedChallenge)

        let scopes = Set((params["scope"] ?? "").split(separator: " ").map(String.init))
        #expect(scopes == Set(XOAuth.defaultScopes))
        #expect(scopes.contains("tweet.write"))
        #expect(scopes.contains("bookmark.write"))

        // Explicit read-only scope override still works.
        let readOnlyAuth = oauth.beginAuthorization(scopes: XOAuth.readOnlyScopes)
        let readOnlyComponents = try #require(
            URLComponents(url: readOnlyAuth.authorizationURL, resolvingAgainstBaseURL: false))
        let readOnlyParams = Dictionary(
            uniqueKeysWithValues: (readOnlyComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let readOnlyScopes = Set((readOnlyParams["scope"] ?? "").split(separator: " ").map(String.init))
        #expect(readOnlyScopes == Set(XOAuth.readOnlyScopes))
    }

    @Test func completeAuthorizationExchangesCodeAndStoresTokens() async throws {
        let store = InMemoryXTokenStore()
        let recorded = Mutex<[URLRequest]>([])
        let oauth = XOAuth(configuration: Self.config, tokenStore: store) { request in
            recorded.withLock { $0.append(request) }
            let json = """
                {
                  "token_type": "bearer",
                  "expires_in": 7200,
                  "access_token": "x-access-1",
                  "scope": "tweet.read users.read bookmark.read list.read offline.access",
                  "refresh_token": "x-refresh-1"
                }
                """
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (Data(json.utf8), response)
        }

        let auth = oauth.beginAuthorization()
        let callback = URL(string: "zwei://oauth/x?code=code-abc&state=\(auth.state)")!
        let tokens = try await oauth.completeAuthorization(callbackURL: callback, request: auth)

        #expect(tokens.accessToken == "x-access-1")
        #expect(tokens.refreshToken == "x-refresh-1")
        #expect(tokens.clientID == "test-x-client-id")
        #expect(try await store.load() == tokens)

        let req = try #require(recorded.withLock { $0.first })
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "https://api.x.com/2/oauth2/token")
        let form = Self.parseFormBody(req.httpBody)
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "code-abc")
        #expect(form["client_id"] == "test-x-client-id")
        #expect(form["redirect_uri"] == "zwei://oauth/x")
        #expect(form["code_verifier"] == auth.codeVerifier)
    }

    @Test func mismatchedStateIsRejectedWithoutExchangingCode() async throws {
        let store = InMemoryXTokenStore()
        let calls = Mutex(0)
        let oauth = XOAuth(configuration: Self.config, tokenStore: store) { request in
            calls.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }

        let auth = oauth.beginAuthorization()
        let callback = URL(string: "zwei://oauth/x?code=code-abc&state=wrong-state")!

        await #expect(throws: XOAuthError.stateMismatch) {
            try await oauth.completeAuthorization(callbackURL: callback, request: auth)
        }
        #expect(calls.withLock { $0 } == 0)
        #expect(try await store.load() == nil)
    }

    @Test func expiredTokenIsRefreshedAndSavedToStore() async throws {
        let store = InMemoryXTokenStore()
        let expired = XTokens(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            expiresAt: Date().addingTimeInterval(-60),
            scope: "tweet.read users.read bookmark.read list.read offline.access"
        )
        try await store.save(expired)

        let recorded = Mutex<[URLRequest]>([])
        let oauth = XOAuth(configuration: Self.config, tokenStore: store) { request in
            recorded.withLock { $0.append(request) }
            let json = """
                {
                  "token_type": "bearer",
                  "expires_in": 7200,
                  "access_token": "fresh-access",
                  "scope": "tweet.read users.read bookmark.read list.read offline.access",
                  "refresh_token": "fresh-refresh"
                }
                """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }

        let valid = try await oauth.validAccessToken()
        #expect(valid == "fresh-access")
        #expect(try await store.load()?.accessToken == "fresh-access")
        #expect(try await store.load()?.refreshToken == "fresh-refresh")

        let req = try #require(recorded.withLock { $0.first })
        let form = Self.parseFormBody(req.httpBody)
        #expect(form["grant_type"] == "refresh_token")
        #expect(form["refresh_token"] == "old-refresh")
        #expect(form["client_id"] == "test-x-client-id")
    }

    @Test func disconnectRemovesTokensEvenWhenRevokeFails() async throws {
        let store = InMemoryXTokenStore()
        try await store.save(
            XTokens(
                accessToken: "secret-token",
                refreshToken: "secret-refresh",
                expiresAt: Date().addingTimeInterval(3600),
                scope: "tweet.read"
            ))

        let oauth = XOAuth(configuration: Self.config, tokenStore: store) { _ in
            throw URLError(.notConnectedToInternet)
        }

        try await oauth.disconnect()
        #expect(try await store.load() == nil)
    }

    @Test func syncedTokenWorksAndRefreshesWithoutLocalClientID() async throws {
        let store = InMemoryXTokenStore()
        try await store.save(
            XTokens(
                accessToken: "synced-expired",
                refreshToken: "synced-refresh",
                expiresAt: Date().addingTimeInterval(-60),
                scope: "tweet.read",
                clientID: "synced-x-client-id"
            ))

        let recorded = Mutex<[URLRequest]>([])
        let companionConfig = XOAuthConfiguration(clientID: "", redirectURI: URL(string: "zwei://oauth/x")!)
        let oauth = XOAuth(configuration: companionConfig, tokenStore: store) { request in
            recorded.withLock { $0.append(request) }
            let json = """
                {
                  "token_type": "bearer",
                  "expires_in": 7200,
                  "access_token": "synced-fresh",
                  "scope": "tweet.read",
                  "refresh_token": "synced-refresh-2"
                }
                """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }

        let token = try await oauth.validAccessToken()
        #expect(token == "synced-fresh")
        #expect(try await store.load()?.clientID == "synced-x-client-id")

        let req = try #require(recorded.withLock { $0.first })
        let form = Self.parseFormBody(req.httpBody)
        #expect(form["client_id"] == "synced-x-client-id")
    }

    private static func parseFormBody(_ data: Data?) -> [String: String] {
        guard let data, let text = String(data: data, encoding: .utf8) else { return [:] }
        var components = URLComponents()
        components.percentEncodedQuery = text
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
}
