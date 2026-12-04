import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

/// Token usage reported by a scripted reply in tests (for testing cache hits, cold detection and estimated cost).
public struct ScriptedUsage: Sendable, Hashable {
    public var input: Int
    public var output: Int
    public var cached: Int

    public init(input: Int, output: Int = 50, cached: Int = 0) {
        self.input = input
        self.output = output
        self.cached = cached
    }
}

/// One scripted answer from a ``ScriptedProvider``.
public enum ScriptedReply: Sendable, Hashable {
    /// Streams this text and finishes.
    case text(String)
    /// Fails the call with this provider error message. Reuse real providers' wording (for example Gemini's
    /// "RESOURCE_EXHAUSTED" 429 text) when a test depends on how the error is classified.
    case failure(String)
    /// Sends nothing for this long, as a stalled connection would, then fails. The kit cannot cancel a fake's
    /// wait, so the call stays busy for the whole duration even after the engine gives up on it.
    case stall(for: Duration)
    /// Asks to call a tool with these string arguments. The kit runs the tool and calls the model again with its
    /// result, which takes the next scripted reply.
    case toolCall(String, [String: String])
}

/// A fake model provider for tests and SwiftUI previews.
///
/// It plugs into PiDurableKit's custom-provider hook (a kit `FauxProvider` with a responder), so the engine's real
/// agent loop runs against it. Give it the production provider and model ids (for example `google` / `gemini-4-hydrogen`)
/// so the engine cannot tell it apart from the real one.
///
/// Replies are used in order, one per model call. With none left, a call fails with "No scripted reply".
public final class ScriptedProvider: Sendable {
    public let id: String
    public let models: [String]
    private let state = Mutex(State())
    let faux: FauxProvider

    private struct State {
        var queue: [(reply: ScriptedReply, usage: ScriptedUsage?)] = []
        var deliveredUsages: [ScriptedUsage?] = []
        var requests: [ScriptedRequest] = []
    }

    /// - Parameters:
    ///   - id: The provider id, for example `google`.
    ///   - models: Its model ids, for example the Gemini Brains' (`Brain.geminiBrains.map(\.modelID)`).
    ///   - tokensPerSecond: Paces streaming in real time. Unpaced text arrives in one commit, with no deltas, so the
    ///     default paces it quickly enough for tests yet slowly enough to stream. Lower it to stop a reply mid-stream.
    public init(id: String, models: [String], tokensPerSecond: Double? = 200) {
        self.id = id
        self.models = models
        faux = FauxProvider(
            id: ProviderID(id),
            models: models.map { FauxProvider.Model(id: $0, reasoning: true, contextWindow: GeminiProvider.contextWindow) },
            tokensPerSecond: tokensPerSecond)
    }

    /// Queues replies for the next model calls.
    public func script(_ replies: ScriptedReply...) {
        state.withLock {
            $0.queue.append(contentsOf: replies.map { ($0, nil) })
        }
    }

    /// Queues one reply with explicit token usage (input, output and cached tokens).
    public func script(_ reply: ScriptedReply, usage: ScriptedUsage) {
        state.withLock {
            $0.queue.append((reply, usage))
        }
    }

    /// Pops the scripted usage associated with the most recently delivered response, if any.
    func takeDeliveredUsage() -> ScriptedUsage? {
        state.withLock { state in
            guard !state.deliveredUsages.isEmpty else { return nil }
            return state.deliveredUsages.removeFirst()
        }
    }

    /// Every call this provider received, in call order.
    public var requests: [ScriptedRequest] { state.withLock { $0.requests } }

    /// The latest user prompt of every call this provider received, in call order.
    public var receivedPrompts: [String] { requests.map(\.prompt) }

    /// Registers with the kit and installs the responder that plays the script.
    func install(into models: Models) async throws {
        try await models.register(faux)
        try await faux.respond { [self] messages, _ in
            let request = ScriptedRequest(
                transcript: messages.compactMap { message in
                    switch message {
                    case .user(let user): ScriptedRequest.Turn(role: .user, text: user.text)
                    case .assistant(let assistant): ScriptedRequest.Turn(role: .assistant, text: assistant.text)
                    default: nil
                    }
                },
                toolResults: messages.compactMap { message in
                    if case .toolResult(let result) = message { return result.text }
                    return nil
                })
            let next = self.state.withLock { state -> ScriptedReply? in
                state.requests.append(request)
                guard !state.queue.isEmpty else {
                    state.deliveredUsages.append(nil)
                    return nil
                }
                let item = state.queue.removeFirst()
                state.deliveredUsages.append(item.usage)
                return item.reply
            }
            switch next {
            case .text(let text): return .text(text)
            case .failure(let message): return .error(message)
            case .toolCall(let name, let arguments):
                return FauxResponse([.toolCall(name, arguments.mapValues(JSONValue.string))])
            case .stall(let duration):
                try? await Task.sleep(for: duration)
                return .error("Stalled call ended")
            case nil: return .error("No scripted reply")
            }
        }
    }
}

/// What one call to a ``ScriptedProvider`` was asked: the user and assistant turns the model saw.
public struct ScriptedRequest: Sendable, Hashable {
    public struct Turn: Sendable, Hashable {
        public var role: Role
        public enum Role: Sendable, Hashable { case user, assistant }
        public var text: String
    }

    public var transcript: [Turn]
    /// Tool result texts seen in this model call, in order.
    public var toolResults: [String] = []

    /// The last user turn's text.
    public var prompt: String { transcript.last { $0.role == .user }?.text ?? "" }
}
