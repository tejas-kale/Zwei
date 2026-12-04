import Foundation
import PiDurableKit
import ZweiDomain

/// Gemini for the kit: its built-in Google Generative AI adapter, registered as a `CustomProvider` with explicit
/// model entries for the three Brains (the runner's `Models` has `builtinProviders: false`, so nothing else is
/// registered and no catalog is fetched). The paid AI Studio key comes from the Keychain through the app.
public enum GeminiProvider {
    /// AI Studio's Gemini API.
    public static let defaultBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    /// Context window registered for every Gemini Brain.
    public static let contextWindow = 1_048_576

    static func provider(apiKey: String, baseURL: URL) -> CustomProvider {
        CustomProvider(
            id: ProviderID(Brain.provider), name: "Gemini", baseURL: baseURL, api: .googleGenerativeAI,
            apiKey: apiKey,
            models: Brain.geminiBrains.map { brain in
                CustomProvider.Model(
                    id: brain.modelID, name: "Gemini \(brain.displayName)", reasoning: true, input: ["text", "image"],
                    contextWindow: contextWindow, maxTokens: 65_536)
            })
    }
}
