import Foundation

/// Which model wrote a reply: the provider (`google` or `mlx`) and its model id (for example `gemini-4-hydrogen`).
public struct ModelID: Hashable, Codable, Sendable, CustomStringConvertible {
    public var provider: String
    public var model: String

    public init(provider: String, model: String) {
        self.provider = provider
        self.model = model
    }

    public var description: String { "\(provider)/\(model)" }

    /// The Brain this model is, if it is one.
    public var brain: Brain? {
        guard let matched = Brain(modelID: model), matched.provider == provider else { return nil }
        return matched
    }
}

/// One of the four models that can run a Turn: three on Gemini (Lite, Hydrogen, Neon) and Private on-device.
/// One Brain runs the whole Turn.
public enum Brain: String, Hashable, Codable, Sendable, CaseIterable {
    /// Quick replies.
    case lite
    /// Most Turns; also the Writer and Routing's fallback.
    case hydrogen
    /// Hard ones.
    case neon
    /// Local on-device model, chosen only by the per-device Private toggle.
    case `private`

    /// The three Gemini Brains: the ones Routing, Step-up and Spend range over.
    public static let geminiBrains: [Brain] = [.lite, .hydrogen, .neon]

    /// The kit provider id for Gemini Brains.
    public static let provider = "google"

    /// The kit provider id for local on-device Brains.
    public static let localProvider = "mlx"

    /// The Private model id used on macOS.
    public static let macOSPrivateModelID = "mlx-community/Qwen3.5-35B-A3B-OptiQ-4bit"

    /// The Private model id used on iOS.
    public static let iOSPrivateModelID = "mlx-community/Qwen3.5-4B-MLX-4bit"

    /// Whether the Private model reasons before answering (its chat template's thinking switch): on for the Mac's
    /// larger model, off for the iPhone's, which answers straight away.
    public static func privateModelThinks(macOS: Bool) -> Bool { macOS }

    /// Whether this device's Private model reasons before answering.
    public static var privateModelThinks: Bool {
        #if os(macOS)
            privateModelThinks(macOS: true)
        #else
            privateModelThinks(macOS: false)
        #endif
    }

    /// Whether this Brain runs on Gemini (rather than locally on the device).
    public var isGemini: Bool { self != .private }

    /// The kit provider id this Brain is served under.
    public var provider: String {
        switch self {
        case .lite, .hydrogen, .neon: Self.provider
        case .private: Self.localProvider
        }
    }

    /// The provider model id for this Brain on the current platform.
    public var modelID: String {
        switch self {
        case .lite: "gemini-3.5-flash-lite"
        case .hydrogen: "gemini-4-hydrogen"
        case .neon: "gemini-4-neon"
        case .private:
            #if os(macOS)
                Self.macOSPrivateModelID
            #else
                Self.iOSPrivateModelID
            #endif
        }
    }

    public var model: ModelID { ModelID(provider: provider, model: modelID) }

    public var displayName: String {
        switch self {
        case .lite: "Lite"
        case .hydrogen: "Hydrogen"
        case .neon: "Neon"
        case .private: "Private"
        }
    }

    /// Maps a model id (for example `gemini-4-hydrogen` or either platform's Private model id) back to its Brain.
    public init?(modelID: String) {
        if modelID == Self.macOSPrivateModelID || modelID == Self.iOSPrivateModelID {
            self = .private
            return
        }
        guard let matched = Self.allCases.first(where: { $0.modelID == modelID }) else { return nil }
        self = matched
    }

    /// This Brain followed by the Brains it steps up to when a call fails before any output or tool call:
    /// Lite → Hydrogen → Neon, Hydrogen → Neon, Neon → Hydrogen. Private never steps up.
    public var stepUpChain: [Brain] {
        switch self {
        case .lite: [.lite, .hydrogen, .neon]
        case .hydrogen: [.hydrogen, .neon]
        case .neon: [.neon, .hydrogen]
        case .private: [.private]
        }
    }
}

/// How a reply's Brain was chosen and what the Turn used, shown in the Brain dot pop-up.
public struct TurnMetadata: Hashable, Codable, Sendable {
    /// How the Turn's Brain was picked.
    public enum Origin: Hashable, Codable, Sendable {
        /// Chosen by Routing without stepping up.
        case routed
        /// Chosen by the user via Force.
        case forced
        /// Routed to `from`, then stepped up before any output or tool call.
        case steppedUp(from: Brain)
        /// Run on the Private Brain because this device's Private toggle was on (no Routing, no Step-up).
        case `private`

        /// The short label shown in the Brain dot pop-up (`nil` when routed without stepping up).
        public var label: String? {
            switch self {
            case .routed: nil
            case .forced: "forced"
            case .steppedUp(let brain): "↑ from \(brain.displayName)"
            case .private: "private"
            }
        }
    }

    public var origin: Origin
    /// Elapsed Turn duration in milliseconds, if measured.
    public var durationMs: Int?
    /// Input tokens reported by the provider.
    public var inputTokens: Int?
    /// Output tokens reported by the provider.
    public var outputTokens: Int?
    /// Cached input tokens reported by the provider.
    public var cachedTokens: Int?
    /// Estimated cost in USD for the Turn (tokens × list prices; always an estimate).
    public var estimatedCostUSD: Double?
    /// Where Core sat in the working context for this Turn (§3.8).
    public var corePlacement: CorePlacement?

    public init(
        origin: Origin = .routed,
        durationMs: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        estimatedCostUSD: Double? = nil,
        corePlacement: CorePlacement? = nil
    ) {
        self.origin = origin
        self.durationMs = durationMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.corePlacement = corePlacement
    }
}
