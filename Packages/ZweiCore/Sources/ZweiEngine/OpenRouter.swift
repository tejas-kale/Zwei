import Foundation
import PiDurableKit
import ZweiDomain

/// How the engine reaches OpenRouter: my ordered model list, through the kit's OpenAI-compatible provider, under
/// zero data retention.
///
/// Every model is registered under ``ZweiDomain/ModelID/openRouterProvider`` with OpenRouter's
/// `provider: {zdr: true, data_collection: "deny"}` routing, so OpenRouter may route each request only to
/// zero-data-retention endpoints. The engine checks that routing on what it registered before every call and refuses
/// any OpenRouter call without it (``ReplyFailure/zeroRetentionRequired``).
///
/// The API key is not here: it lives in the engine's credential store (the Keychain in the app), set with
/// ``ChatEngine/setOpenRouterKey(_:)``.
public struct OpenRouter: Sendable {
    /// OpenRouter model ids, most preferred first. A rate-limited model falls back to the next one.
    public var models: [String]
    let fake: ScriptedOpenRouter?

    public init(models: [String]) {
        self.models = models
        fake = nil
    }

    /// A ``ScriptedOpenRouter`` fake standing in for OpenRouter, for tests and previews.
    public static func scripted(_ fake: ScriptedOpenRouter, models: [String]) -> OpenRouter {
        OpenRouter(models: models, fake: fake)
    }

    private init(models: [String], fake: ScriptedOpenRouter?) {
        self.models = models
        self.fake = fake
    }

    static let baseURL = URL(string: "https://openrouter.ai/api/v1")!

    /// OpenRouter's provider routing that every request carries. `zdr` limits routing to zero-data-retention
    /// endpoints; `data_collection: deny` also excludes providers that collect data.
    static let zeroRetentionRouting: JSONObject = ["zdr": true, "data_collection": "deny"]

    static let providerID = ProviderID(ModelID.openRouterProvider)

    /// The kit provider: each model sends ``zeroRetentionRouting`` as the request's `provider` object (pi-ai's
    /// `compat.openRouterRouting`). The kit sends a custom provider's own key, not one from its credential store, so
    /// the engine registers it again whenever the key changes.
    func provider(apiKey: String?) -> CustomProvider {
        CustomProvider(
            id: Self.providerID, name: "OpenRouter", baseURL: Self.baseURL, api: .openAICompletions, apiKey: apiKey,
            models: models.map { CustomProvider.Model(id: $0, compat: ["openRouterRouting": .object(Self.zeroRetentionRouting)]) })
    }
}

/// The engine's zero-retention gate: which models a call may go to.
struct ZeroRetentionGate: Sendable {
    /// The OpenRouter models whose registered kit provider carries the zero-retention routing.
    private let openRouterModels: Set<String>

    init(registered provider: CustomProvider?) {
        guard let provider else {
            openRouterModels = []
            return
        }
        openRouterModels = Set(
            provider.models.filter { model in
                guard case .object(let routing)? = model.compat?["openRouterRouting"] else { return false }
                return routing["zdr"] == .bool(true)
            }.map(\.id))
    }

    /// Whether a call to `model` may be sent. Any provider that looks like OpenRouter must be Zwei's registered
    /// zero-retention one, with the routing in place.
    func permits(_ model: ModelID) -> Bool {
        guard Self.isOpenRouter(model.provider) else { return true }
        return model.provider == ModelID.openRouterProvider && openRouterModels.contains(model.model)
    }

    /// Whether calls to `model` run under a zero-retention guarantee, for the audit log.
    func zeroRetention(_ model: ModelID) -> Bool {
        if model.provider == "apple" { return true }
        return Self.isOpenRouter(model.provider) && permits(model)
    }

    static func isOpenRouter(_ provider: String) -> Bool { provider.lowercased().contains("openrouter") }
}
