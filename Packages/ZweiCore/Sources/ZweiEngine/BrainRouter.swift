import Foundation
import Synchronization
import ZweiDomain

/// Chooses which Brain should run a Turn from your message and the last few Source entries.
public protocol BrainRouter: Sendable {
    /// Picks a Brain for `message`, given the recent Source entries before it (never Core).
    func route(message: String, recentEntries: [SourceEntry]) async throws -> Brain
}

/// A router that always picks one fixed Brain, for previews and default test setups.
public struct FixedBrainRouter: BrainRouter, Sendable {
    public let brain: Brain

    public init(_ brain: Brain = .hydrogen) { self.brain = brain }

    public func route(message: String, recentEntries: [SourceEntry]) async throws -> Brain { brain }
}

/// A fake router for tests: returns scripted outcomes in order and records every request it received.
public final class ScriptedRouter: BrainRouter, Sendable {
    public struct Request: Sendable, Hashable {
        public let message: String
        public let recentEntries: [SourceEntry]
    }

    private struct State {
        var queue: [Result<Brain, any Error>] = []
        var requests: [Request] = []
    }

    private let state = Mutex(State())
    private let fallback: Brain

    public init(default fallback: Brain = .hydrogen) {
        self.fallback = fallback
    }

    /// Queues Brains to return for the next routing calls.
    public func script(_ brains: Brain...) {
        state.withLock { $0.queue.append(contentsOf: brains.map(Result.success)) }
    }

    /// Queues a failure for the next routing call.
    public func scriptFailure(_ error: any Error) {
        state.withLock { $0.queue.append(.failure(error)) }
    }

    public var requests: [Request] { state.withLock { $0.requests } }

    public func route(message: String, recentEntries: [SourceEntry]) async throws -> Brain {
        let next = state.withLock { state -> Result<Brain, any Error>? in
            state.requests.append(Request(message: message, recentEntries: recentEntries))
            return state.queue.isEmpty ? nil : state.queue.removeFirst()
        }
        guard let next else { return fallback }
        return try next.get()
    }
}

/// Errors from ``Decision1Router``.
public enum Decision1Error: Error, Sendable, Equatable {
    case invalidResponse
    case httpError(statusCode: Int, body: String)
    case missingAnswer
    case unknownChoice(String)
}

/// Small hand-written `URLSession` client for Gemini Decision-1 (`POST /v1beta/decisions`).
///
/// Sends one `choice` question over the available Brains, given the user's message and the last ~8 Source entries.
/// Core is never sent. Callers fall back to Hydrogen if this throws.
public final class Decision1Router: BrainRouter, Sendable {
    public static let modelID = "gemini-decision-1"
    public static let defaultRecentEntriesLimit = 8
    /// The Brain used when routing fails or returns a Brain that cannot run. Lite, to keep costs down.
    public static let fallbackBrain: Brain = .lite

    private let apiKey: String
    private let endpoint: URL
    private let session: URLSession
    private let timeout: TimeInterval
    private let availableBrains: [Brain]

    public init(
        apiKey: String,
        baseURL: URL = GeminiProvider.defaultBaseURL,
        session: URLSession = .shared,
        timeout: TimeInterval = 10,
        availableBrains: [Brain] = Brain.geminiBrains
    ) {
        self.apiKey = apiKey
        self.endpoint = baseURL.appendingPathComponent("decisions")
        self.session = session
        self.timeout = timeout
        self.availableBrains = availableBrains.filter(\.isGemini)
    }

    public func route(message: String, recentEntries: [SourceEntry]) async throws -> Brain {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let payload = RequestBody(
            model: Self.modelID,
            input: Self.formatInput(message: message, recentEntries: recentEntries),
            questions: [
                "brain": Question(
                    type: "choice",
                    instructions:
                        "Choose the cheapest Brain that can give an acceptable answer to the current user message, "
                        + "considering the recent chat context. Cost matters more than polish: a slightly weaker answer "
                        + "from a cheaper Brain is preferred. Pick a more capable Brain only when the cheaper one would "
                        + "clearly fail or get it wrong. When unsure, choose the cheaper Brain.",
                    criteria: Self.criteria(for: availableBrains))
            ])
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Decision1Error.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(decoding: data, as: UTF8.self)
            throw Decision1Error.httpError(statusCode: http.statusCode, body: body)
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        guard let choice = decoded.answers["brain"]?.choice else {
            throw Decision1Error.missingAnswer
        }
        guard let brain = Brain(modelID: choice), availableBrains.contains(brain) else {
            throw Decision1Error.unknownChoice(choice)
        }
        return brain
    }

    static func formatInput(message: String, recentEntries: [SourceEntry]) -> String {
        let contextLines = recentEntries.suffix(defaultRecentEntriesLimit).compactMap { entry -> String? in
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            switch entry.kind {
            case .message: return "User: \(text)"
            case .reply: return "Zwei: \(text)"
            default: return nil
            }
        }
        if contextLines.isEmpty {
            return "Current user message:\n\(message)"
        }
        return "Recent messages:\n" + contextLines.joined(separator: "\n") + "\n\nCurrent user message:\n\(message)"
    }

    private static func criteria(for brains: [Brain]) -> [String: String] {
        var map: [String: String] = [:]
        for brain in brains {
            switch brain {
            case .lite:
                map[brain.modelID] =
                    "Cheapest. The default: most messages, including everyday questions, casual chat, lookups, "
                    + "short drafts, summaries, simple tool use and light reasoning."
            case .hydrogen:
                map[brain.modelID] =
                    "Mid-cost. Only when the cheapest Brain would likely fail: several dependent tool calls, long "
                    + "or careful drafting, or reasoning across many steps."
            case .neon:
                map[brain.modelID] =
                    "Most expensive. Only for clearly hard work: deep analysis, hard debugging, architecture, or "
                    + "nuanced synthesis where a weaker answer would be wrong, not just less polished."
            case .private:
                continue
            }
        }
        return map
    }

    private struct RequestBody: Encodable {
        let model: String
        let input: String
        let questions: [String: Question]
    }

    private struct Question: Encodable {
        let type: String
        let instructions: String
        let criteria: [String: String]
    }

    private struct ResponseBody: Decodable {
        struct Answer: Decodable {
            let choice: String
            let confidence: Double?
        }
        let answers: [String: Answer]
    }
}
