import Foundation

/// Everything about the Private Brain that differs from one device to another: which model it runs (from which
/// pinned Hugging Face commit), whether that model reasons before answering, its working-context budget, and the
/// device's rules for downloading and memory. The Mac and the iPhone each have one; ``thisDevice`` is chosen when
/// Zwei is built.
public struct PrivateModelProfile: Sendable, Hashable {
    /// The Hugging Face repository id, which is also the Private Brain's model id.
    public var modelID: String
    public let displayName: String
    public let quantization: String
    /// The repository commit every file is fetched from.
    public var revision: String
    /// The download size Hugging Face publishes.
    public var approximateBytes: Int64
    /// Whether the model reasons before answering (its chat template's thinking switch).
    public var thinks: Bool
    /// The working context's maximum size, in tokens.
    public var contextMaxTokens: Int
    /// The tail kept word for word on every compaction, in tokens.
    public var contextKeepRecentTokens: Int
    /// Whether the model downloads only on Wi-Fi, never over mobile data.
    public var downloadsOnlyOnWiFi: Bool
    /// Whether the model is unloaded when Zwei goes to the background (else after idling).
    public var unloadsInBackground: Bool

    /// The Mac: Qwen3.5-35B-A3B (mixed 4/8-bit), thinking, a 32K working context, any network, unloaded after idling.
    public static let mac = PrivateModelProfile(
        modelID: "mlx-community/Qwen3.5-35B-A3B-OptiQ-4bit",
        displayName: "Qwen3.5 35B-A3B",
        quantization: "Mixed 4/8-bit",
        revision: "64e073bdd6d8805271789b44f14e0c8a35086c1b",
        approximateBytes: 22_166_000_000,
        thinks: true,
        contextMaxTokens: 32_000,
        contextKeepRecentTokens: 8_000,
        downloadsOnlyOnWiFi: false,
        unloadsInBackground: false)

    /// The iPhone: Qwen3.5-4B (4-bit), answering straight away, an 8K working context, Wi-Fi only, unloaded in the
    /// background so iOS doesn't end Zwei for its memory.
    public static let iPhone = PrivateModelProfile(
        modelID: "mlx-community/Qwen3.5-4B-MLX-4bit",
        displayName: "Qwen3.5 4B",
        quantization: "4-bit",
        revision: "32f3e8ecf65426fc3306969496342d504bfa13f3",
        approximateBytes: 3_061_000_000,
        thinks: false,
        contextMaxTokens: 8_000,
        contextKeepRecentTokens: 2_000,
        downloadsOnlyOnWiFi: true,
        unloadsInBackground: true)

    /// Every device's profile: a reply synced from the other device names its model.
    public static let all: [PrivateModelProfile] = [mac, iPhone]

    /// This device's profile.
    public static var thisDevice: PrivateModelProfile {
        #if os(macOS)
            mac
        #else
            iPhone
        #endif
    }
}
