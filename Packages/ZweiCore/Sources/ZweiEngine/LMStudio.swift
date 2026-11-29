import Darwin
import Foundation
import PiDurableKit
import ZweiDomain

/// Whether the Mac's LM Studio server is configured and answering its reachability check.
public enum MacReachability: Sendable, Hashable {
    /// No LM Studio address or model is set.
    case notConfigured
    /// Waiting for the Mac's LM Studio server to answer.
    case checking
    /// The Mac's LM Studio server answered within the probe timeout.
    case reachable
    /// The Mac's LM Studio server did not answer in time or refused the connection.
    case unreachable
}

/// How the engine reaches LM Studio on the owner's Mac, through the kit's OpenAI-compatible provider.
///
/// On macOS this defaults to localhost (`http://127.0.0.1:1234`); on iOS the owner sets the Mac's Tailscale address
/// in Settings. Before routing P2 work to the Mac, the engine probes `GET /v1/models` with a short timeout so a
/// sleeping or absent Mac is skipped quickly.
public struct LMStudio: Sendable {
    /// The default local LM Studio server address on macOS.
    public static let localDefaultAddress = "http://127.0.0.1:1234"

    /// The OpenAI-compatible base URL, ending in `/v1` (for example `http://mac.ts.net:1234/v1`).
    public var baseURL: URL
    /// The model id loaded in LM Studio (for example `qwen2.5-14b-instruct`).
    public var model: String
    /// The model's context window in tokens.
    public var contextWindow: Int
    /// How long the reachability probe waits before treating the Mac as unreachable.
    public var probeTimeout: Duration
    /// Optional per-call timeout override for LM Studio calls; `nil` uses the engine's `callTimeout`.
    public var callTimeout: CallTimeout?
    let fake: ScriptedLMStudio?

    public init(
        baseURL: URL, model: String, contextWindow: Int = 32_768, probeTimeout: Duration = .seconds(2),
        callTimeout: CallTimeout? = nil
    ) {
        self.baseURL = baseURL
        self.model = model
        self.contextWindow = contextWindow
        self.probeTimeout = probeTimeout
        self.callTimeout = callTimeout
        fake = nil
    }

    /// A ``ScriptedLMStudio`` fake standing in for LM Studio on the wire, for tests and previews.
    public static func scripted(
        _ fake: ScriptedLMStudio,
        baseURL: URL = URL(string: "http://mac.ts.net:1234/v1")!,
        model: String,
        contextWindow: Int = 32_768,
        probeTimeout: Duration = .milliseconds(200),
        callTimeout: CallTimeout? = nil
    ) -> LMStudio {
        LMStudio(
            baseURL: baseURL, model: model, contextWindow: contextWindow, probeTimeout: probeTimeout,
            callTimeout: callTimeout, fake: fake)
    }

    private init(
        baseURL: URL, model: String, contextWindow: Int, probeTimeout: Duration, callTimeout: CallTimeout?,
        fake: ScriptedLMStudio?
    ) {
        self.baseURL = baseURL
        self.model = model
        self.contextWindow = contextWindow
        self.probeTimeout = probeTimeout
        self.callTimeout = callTimeout
        self.fake = fake
    }

    #if os(macOS)
    /// Whether loopback addresses (`localhost`, `127.0.0.1`, `::1`) are allowed by default on this platform.
    public static let defaultAllowLoopback = true
    #else
    /// Whether loopback addresses (`localhost`, `127.0.0.1`, `::1`) are allowed by default on this platform.
    public static let defaultAllowLoopback = false
    #endif

    /// Normalises a user-entered LM Studio address into a `/v1` base URL, or `nil` if empty, invalid, or on a
    /// disallowed host.
    ///
    /// Accepts bare `host:port` (adds `http://`), `http://host:1234` (appends `/v1`), and `http://host:1234/v1/`.
    /// Only Tailscale hosts (`*.ts.net`, CGNAT IPv4 `100.64.0.0/10`, Tailscale IPv6 `fd7a:115c:a1e0::/48`) are
    /// permitted, plus loopback (`localhost`, `127.0.0.1`, `::1`) when `allowLoopback` is `true` (default on macOS).
    public static func normalizedBaseURL(
        from address: String, allowLoopback: Bool = defaultAllowLoopback
    ) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme: String
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            withScheme = trimmed
        } else {
            withScheme = "http://\(trimmed)"
        }
        guard var components = URLComponents(string: withScheme),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty,
            isAllowedHost(host, allowLoopback: allowLoopback)
        else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        components.path = path
        return components.url
    }

    private static func isAllowedHost(_ rawHost: String, allowLoopback: Bool) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }

        if allowLoopback, host == "localhost" { return true }

        // Tailscale MagicDNS hostname (*.ts.net with a non-empty label before .ts.net)
        if host.hasSuffix(".ts.net"), host.count > ".ts.net".count {
            return true
        }

        // IPv4: Tailscale CGNAT 100.64.0.0/10 (100.64.0.0 - 100.127.255.255), or 127.0.0.1 when loopback is allowed.
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            if (ip & 0xFFC0_0000) == 0x6440_0000 { return true }
            if allowLoopback, ip == 0x7F00_0001 { return true }
            return false
        }

        // IPv6: Tailscale ULA fd7a:115c:a1e0::/48, or ::1 when loopback is allowed.
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            if bytes.count == 16 {
                if bytes[0] == 0xFD, bytes[1] == 0x7A, bytes[2] == 0x11,
                    bytes[3] == 0x5C, bytes[4] == 0xA1, bytes[5] == 0xE0
                {
                    return true
                }
                if allowLoopback, bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                    return true
                }
            }
            return false
        }

        return false
    }

    static let providerID = ProviderID(ModelID.lmStudioProvider)

    /// The kit provider for this LM Studio model.
    func provider() -> CustomProvider {
        CustomProvider(
            id: Self.providerID, name: "Mac (LM Studio)", baseURL: baseURL, api: .openAICompletions, apiKey: nil,
            models: [
                CustomProvider.Model(
                    id: model, contextWindow: contextWindow, compat: ["supportsDeveloperRole": false])
            ])
    }

    /// Checks whether LM Studio responds to `GET <baseURL>/models` within ``probeTimeout``.
    func probe() async -> MacReachability {
        let url = baseURL.appendingPathComponent("models")
        let seconds = Double(probeTimeout.components.seconds) + Double(probeTimeout.components.attoseconds) / 1e18
        var probeRequest = URLRequest(url: url)
        probeRequest.httpMethod = "GET"
        probeRequest.timeoutInterval = max(1, seconds)
        let request = probeRequest
        let session = URLSession(configuration: fake?.sessionConfiguration ?? .ephemeral)
        defer { session.invalidateAndCancel() }
        let timeout = probeTimeout
        return await withTaskGroup(of: MacReachability.self) { group in
            group.addTask {
                do {
                    let (_, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        return .unreachable
                    }
                    return .reachable
                } catch {
                    return .unreachable
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .unreachable
            }
            let first = await group.next() ?? .unreachable
            group.cancelAll()
            return first
        }
    }
}
