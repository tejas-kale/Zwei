import Foundation

/// Which model wrote a reply: the provider (`google`) and its model id (for example `gemini-4-hydrogen`).
public struct ModelID: Hashable, Codable, Sendable, CustomStringConvertible {
    public var provider: String
    public var model: String

    public init(provider: String, model: String) {
        self.provider = provider
        self.model = model
    }

    public var description: String { "\(provider)/\(model)" }

    /// The Brain this model is, if it is one.
    public var brain: Brain? { Brain.allCases.first { $0.model == self } }
}

/// One of the three Gemini models that can run a Turn. One Brain runs the whole Turn.
public enum Brain: String, Hashable, Codable, Sendable, CaseIterable {
    /// Quick replies.
    case lite
    /// Most Turns; also the Writer and Routing's fallback.
    case hydrogen
    /// Hard ones.
    case neon

    /// The kit provider id every Brain is served under.
    public static let provider = "google"

    /// The Gemini model id.
    public var modelID: String {
        switch self {
        case .lite: "gemini-3.5-flash-lite"
        case .hydrogen: "gemini-4-hydrogen"
        case .neon: "gemini-4-neon"
        }
    }

    public var model: ModelID { ModelID(provider: Self.provider, model: modelID) }

    public var displayName: String {
        switch self {
        case .lite: "Lite"
        case .hydrogen: "Hydrogen"
        case .neon: "Neon"
        }
    }

    /// Maps a Gemini model id (for example `gemini-4-hydrogen`) back to its Brain.
    public init?(modelID: String) {
        guard let matched = Self.allCases.first(where: { $0.modelID == modelID }) else { return nil }
        self = matched
    }

    /// This Brain followed by the Brains it steps up to when a call fails before any output or tool call:
    /// Lite → Hydrogen → Neon, Hydrogen → Neon, Neon → Hydrogen.
    public var stepUpChain: [Brain] {
        switch self {
        case .lite: [.lite, .hydrogen, .neon]
        case .hydrogen: [.hydrogen, .neon]
        case .neon: [.neon, .hydrogen]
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

        /// The short label shown in the Brain dot pop-up (`nil` when routed without stepping up).
        public var label: String? {
            switch self {
            case .routed: nil
            case .forced: "forced"
            case .steppedUp(let brain): "↑ from \(brain.displayName)"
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
