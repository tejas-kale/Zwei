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

    /// Normalises a user-entered LM Studio address into a `/v1` base URL, or `nil` if empty or invalid.
    ///
    /// Accepts bare `host:port` (adds `http://`), `http://host:1234` (appends `/v1`), and `http://host:1234/v1/`.
    public static func normalizedBaseURL(from address: String) -> URL? {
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
            let host = components.host, !host.isEmpty
        else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        components.path = path
        return components.url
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
