import Foundation
import PiDurableKit
import Synchronization
import ZweiDomain

/// One scripted answer from a ``ScriptedProvider``.
public enum ScriptedReply: Sendable, Hashable {
    /// Streams this text and finishes.
    case text(String)
    /// Fails the call with this provider error message. Reuse real providers' wording (for example the kit's
    /// "Private Cloud Compute quota limit reached until …") when a test depends on how the error is classified.
    case failure(String)
    /// Never answers, as a stalled connection would. Only the engine's ``CallTimeout`` or a stop ends it.
    case stall
}

/// A fake model provider for tests and SwiftUI previews.
///
/// It plugs into PiDurableKit's custom-provider hook (a kit `FauxProvider` with a responder), so the engine's real
/// agent loop runs against it. Give it the production provider and model ids (for example `apple` / `on-device`)
/// so the engine cannot tell it apart from the real one.
///
/// Replies are used in order, one per model call. With none left, a call fails with "No scripted reply".
public final class ScriptedProvider: Sendable {
    public let id: String
    public let models: [String]
    private let state = Mutex(State())
    let faux: FauxProvider

    private struct State {
        var queue: [ScriptedReply] = []
        var prompts: [String] = []
    }

    /// - Parameters:
    ///   - id: The provider id, for example `apple`.
    ///   - models: Its model ids, for example `["on-device", "private-cloud-compute"]`.
    ///   - tokensPerSecond: Paces streaming in real time. Unpaced text arrives in one commit, with no deltas, so the
    ///     default paces it quickly enough for tests yet slowly enough to stream. Lower it to stop a reply mid-stream.
    public init(id: String, models: [String], tokensPerSecond: Double? = 200) {
        self.id = id
        self.models = models
        faux = FauxProvider(
            id: ProviderID(id), models: models.map { FauxProvider.Model(id: $0) }, tokensPerSecond: tokensPerSecond)
    }

    /// Queues replies for the next model calls.
    public func script(_ replies: ScriptedReply...) {
        state.withLock { $0.queue.append(contentsOf: replies) }
    }

    /// The latest user prompt of every call this provider received, in call order.
    public var receivedPrompts: [String] { state.withLock { $0.prompts } }

    /// Registers with the kit and installs the responder that plays the script.
    func install(into models: Models) async throws {
        try await models.register(faux)
        try await faux.respond { [self] messages, _ in
            let prompt = messages.last { if case .user = $0 { true } else { false } }?.text ?? ""
            let next = self.state.withLock { state -> ScriptedReply? in
                state.prompts.append(prompt)
                return state.queue.isEmpty ? nil : state.queue.removeFirst()
            }
            switch next {
            case .text(let text): return .text(text)
            case .failure(let message): return .error(message)
            case .stall:
                // Sleep until the call is cancelled (stop or watchdog), then fail like an aborted request.
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
                return .error("Stalled call ended")
            case nil: return .error("No scripted reply")
            }
        }
    }
}
