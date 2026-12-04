import Foundation
import Synchronization

/// A fake ``LocalModelRuntime`` for tests and SwiftUI previews: plays scripted replies in order, one per call,
/// streaming each word by word, and records every prompt it was given.
public final class ScriptedLocalModelRuntime: LocalModelRuntime {
    /// One scripted answer.
    public enum Reply: Sendable, Hashable {
        /// Streams this text and finishes.
        case text(String)
        /// Streams this text, then fails with this message (or fails at once when the text is empty).
        case failure(String, after: String = "")
        /// Sends nothing until cancelled, as a hung model would.
        case stall
        /// Asks for this tool with these arguments (JSON text, passed on as written, so it can be malformed) and
        /// finishes.
        case toolCall(String, argumentsJSON: String)

        /// Asks for this tool with these string arguments.
        public static func toolCall(_ name: String, _ arguments: [String: String]) -> Reply {
            let data = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data("{}".utf8)
            return .toolCall(name, argumentsJSON: String(decoding: data, as: UTF8.self))
        }
    }

    private struct State {
        var queue: [(reply: Reply, usage: LocalTokenUsage?)] = []
        var prompts: [LocalPrompt] = []
        var loads = 0
        var unloads = 0
        var loaded = false
        var generating = 0
    }

    private let state = Mutex(State())
    private let delay: Duration

    /// - Parameter delay: The pause before each streamed word. Raise it to stop a reply mid-stream.
    public init(delay: Duration = .milliseconds(5)) {
        self.delay = delay
    }

    /// Queues replies for the next calls.
    public func script(_ replies: Reply...) {
        state.withLock { $0.queue.append(contentsOf: replies.map { ($0, nil) }) }
    }

    /// Queues one reply that reports this token usage.
    public func script(_ reply: Reply, usage: LocalTokenUsage) {
        state.withLock { $0.queue.append((reply, usage)) }
    }

    /// Every prompt received, in call order.
    public var prompts: [LocalPrompt] { state.withLock { $0.prompts } }
    /// How many times the weights were loaded.
    public var loadCount: Int { state.withLock { $0.loads } }
    /// How many times the weights were unloaded.
    public var unloadCount: Int { state.withLock { $0.unloads } }
    public var isLoaded: Bool { state.withLock { $0.loaded } }
    /// Whether a call is still generating: false once every stream has finished, failed or been cancelled.
    public var isGenerating: Bool { state.withLock { $0.generating > 0 } }

    public func load() async throws {
        state.withLock { state in
            guard !state.loaded else { return }
            state.loaded = true
            state.loads += 1
        }
    }

    public func unload() async {
        state.withLock { state in
            guard state.loaded else { return }
            state.loaded = false
            state.unloads += 1
        }
    }

    public func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error> {
        let next = state.withLock { state -> (reply: Reply, usage: LocalTokenUsage?)? in
            state.prompts.append(prompt)
            state.generating += 1
            return state.queue.isEmpty ? nil : state.queue.removeFirst()
        }
        let delay = delay
        return AsyncThrowingStream { continuation in
            let task = Task {
                defer { self.state.withLock { $0.generating -= 1 } }
                do {
                    try await self.load()
                    guard let next else { throw LocalModelError("No scripted reply") }
                    let (text, failure): (String, String?)
                    switch next.reply {
                    case .text(let whole): (text, failure) = (whole, nil)
                    case .failure(let message, let after): (text, failure) = (after, message)
                    case .toolCall: (text, failure) = ("", nil)
                    case .stall:
                        while true { try await Task.sleep(for: .seconds(3600)) }
                    }
                    for word in Self.words(text) {
                        try await Task.sleep(for: delay)
                        continuation.yield(.text(word))
                    }
                    if let failure { throw LocalModelError(failure) }
                    if case .toolCall(let name, let arguments) = next.reply {
                        try await Task.sleep(for: delay)
                        continuation.yield(
                            .toolCall(LocalToolCall(id: "call-\(UUID().uuidString)", name: name, argumentsJSON: arguments)))
                    }
                    let usage =
                        next.usage
                        ?? LocalTokenUsage(
                            inputTokens: prompt.messages.reduce(0) { $0 + Self.words($1.text).count },
                            outputTokens: Self.words(text).count)
                    continuation.yield(.usage(usage))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `text` split after each space, so the pieces join back to `text`.
    private static func words(_ text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == " " {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }
}
