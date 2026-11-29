import Darwin
import Foundation
import PiDurableKit
import ZweiDomain

/// Why an LM Studio address or connection check failed.
public enum LMStudioError: Error, LocalizedError, Equatable, Sendable {
    case emptyAddress
    case invalidURL
    case hostNotAllowed(String)
    case httpError(Int)
    case connectionFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .emptyAddress:
            "Enter an LM Studio server address."
        case .invalidURL:
            "That doesn’t look like a valid URL."
        case .hostNotAllowed(let host):
            if LMStudio.defaultAllowLoopback {
                "“\(host)” isn’t allowed. Use localhost (127.0.0.1) or a Tailscale address (*.ts.net or 100.x.y.z)."
            } else {
                "“\(host)” isn’t allowed. Use your Mac’s Tailscale address (*.ts.net or 100.x.y.z)."
            }
        case .httpError(let status):
            "LM Studio answered HTTP \(status)."
        case .connectionFailed(let detail):
            detail
        case .timedOut:
            "Timed out waiting for LM Studio. Check that the local server is running and reachable."
        }
    }
}

/// The outcome of probing an LM Studio server, with a short human-readable reason when unreachable.
public struct LMStudioProbeResult: Sendable, Hashable {
    public var reachability: MacReachability
    public var detail: String?

    public init(reachability: MacReachability, detail: String? = nil) {
        self.reachability = reachability
        self.detail = detail
    }
}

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

    /// Whether loopback addresses (`localhost`, `127.0.0.1`, `::1`) are allowed by default on this platform.
    /// True on macOS, Mac Catalyst, iOS Simulator, and iOS apps running on Apple Silicon Macs.
    public static var defaultAllowLoopback: Bool {
        #if os(macOS) || targetEnvironment(macCatalyst) || targetEnvironment(simulator)
            true
        #else
            ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }

    /// Normalises and validates a user-entered LM Studio address into a `/v1` base URL, throwing a descriptive
    /// ``LMStudioError`` when empty, malformed, or on a disallowed host.
    public static func validatedBaseURL(
        from address: String, allowLoopback: Bool = defaultAllowLoopback
    ) throws(LMStudioError) -> URL {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyAddress }
        let withScheme: String
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            withScheme = trimmed
        } else {
            withScheme = "http://\(trimmed)"
        }
        guard var components = URLComponents(string: withScheme),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty
        else { throw .invalidURL }
        guard isAllowedHost(host, allowLoopback: allowLoopback) else {
            throw .hostNotAllowed(host)
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        components.path = path
        guard let url = components.url else { throw .invalidURL }
        return url
    }

    /// Normalises a user-entered LM Studio address into a `/v1` base URL, or `nil` if empty, invalid, or on a
    /// disallowed host.
    ///
    /// Accepts bare `host:port` (adds `http://`), `http://host:1234` (appends `/v1`), and `http://host:1234/v1/`.
    /// Only Tailscale hosts (`*.ts.net`, CGNAT IPv4 `100.64.0.0/10`, Tailscale IPv6 `fd7a:115c:a1e0::/48`) are
    /// permitted, plus loopback (`localhost`, `127.0.0.1`, `::1`) when `allowLoopback` is `true` (default on macOS).
    public static func normalizedBaseURL(
        from address: String, allowLoopback: Bool = defaultAllowLoopback
    ) -> URL? {
        try? validatedBaseURL(from: address, allowLoopback: allowLoopback)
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
        await probeWithDiagnostics().reachability
    }

    /// Checks whether LM Studio responds to `GET <baseURL>/models` within ``probeTimeout``, returning a short
    /// diagnostic message when unreachable.
    public func probeWithDiagnostics() async -> LMStudioProbeResult {
        await Self.probe(
            baseURL: baseURL, timeout: probeTimeout, sessionConfiguration: fake?.sessionConfiguration ?? .ephemeral)
    }

    /// Fetches the list of model IDs reported by `GET <baseURL>/models`.
    public func fetchModels(timeout: Duration = .seconds(5)) async throws -> [String] {
        try await Self.fetchModels(
            baseURL: baseURL, timeout: timeout, sessionConfiguration: fake?.sessionConfiguration ?? .ephemeral)
    }

    /// Probes any normalised LM Studio `/v1` base URL without requiring a model name first.
    public static func probe(
        baseURL: URL, timeout: Duration = .seconds(3), sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async -> LMStudioProbeResult {
        do {
            _ = try await fetchModels(baseURL: baseURL, timeout: timeout, sessionConfiguration: sessionConfiguration)
            return LMStudioProbeResult(reachability: .reachable)
        } catch let error as LMStudioError {
            return LMStudioProbeResult(reachability: .unreachable, detail: error.localizedDescription)
        } catch {
            return LMStudioProbeResult(reachability: .unreachable, detail: error.localizedDescription)
        }
    }

    /// Fetches available model IDs from an LM Studio server (`GET <baseURL>/models`).
    public static func fetchModels(
        baseURL: URL, timeout: Duration = .seconds(5), sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> [String] {
        let url = baseURL.appendingPathComponent("models")
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(1, seconds)
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.invalidateAndCancel() }
        let finalRequest = request

        enum Outcome: Sendable {
            case success([String])
            case failure(LMStudioError)
        }

        let outcome: Outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await session.data(for: finalRequest)
                    guard let http = response as? HTTPURLResponse else {
                        return .failure(.connectionFailed("LM Studio returned an unexpected response."))
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        return .failure(.httpError(http.statusCode))
                    }
                    return .success(Self.parseModelIDs(from: data))
                } catch let error as URLError {
                    switch error.code {
                    case .cannotConnectToHost:
                        return .failure(.connectionFailed("Connection refused. Is LM Studio’s local server running?"))
                    case .timedOut:
                        return .failure(.timedOut)
                    case .appTransportSecurityRequiresSecureConnection:
                        return .failure(.connectionFailed("Blocked by App Transport Security (HTTP not permitted)."))
                    case .cannotFindHost, .dnsLookupFailed:
                        return .failure(.connectionFailed("Host not found. Check the address and Tailscale connection."))
                    default:
                        return .failure(.connectionFailed(error.localizedDescription))
                    }
                } catch {
                    return .failure(.connectionFailed(error.localizedDescription))
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .failure(.timedOut)
            }
            let first = await group.next() ?? .failure(.timedOut)
            group.cancelAll()
            return first
        }

        switch outcome {
        case .success(let models): return models
        case .failure(let error): throw error
        }
    }

    private struct ModelsResponse: Decodable {
        struct Entry: Decodable {
            let id: String
        }
        let data: [Entry]?
    }

    static func parseModelIDs(from data: Data) -> [String] {
        guard let decoded = try? JSONDecoder().decode(ModelsResponse.self, from: data),
            let entries = decoded.data
        else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for entry in entries {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            result.append(id)
        }
        return result
    }
}
