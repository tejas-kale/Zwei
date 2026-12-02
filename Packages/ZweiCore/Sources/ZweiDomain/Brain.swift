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
}
