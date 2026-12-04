import Foundation
import FoundationModels
import PiDurableKit
import ZweiDomain
import ZweiLocalModel

/// The Private Brain for the kit: a ``LocalModelRuntime`` served under ``Brain/localProvider`` (`mlx`) with the
/// device's Private model id, as ``GeminiProvider`` serves Gemini under `google`.
///
/// The kit takes in-process models through its Foundation Models provider, so the runtime is wrapped as a Foundation
/// Models `LanguageModel` (``LocalRuntimeLanguageModel``): the kit's responder hands it the conversation as a
/// transcript, and its executor turns that into a ``LocalPrompt`` and streams the runtime's text back. Real streaming
/// and stopping come through that path, so a stopped Turn cancels local generation.
enum LocalModelProvider {
    /// The context window registered for the Private model. It matches Gemini's so that ``TurnRunner/kitSettings``
    /// sizes compaction from the Brain's budget alone (``WorkingContextPolicy/budget(for:)``).
    static let contextWindow = GeminiProvider.contextWindow

    static func provider(runtime: any LocalModelRuntime) -> FoundationModelsProvider {
        FoundationModelsProvider(
            id: ProviderID(Brain.localProvider), name: "This device",
            models: [
                FoundationModelsProvider.Model(
                    Brain.private.modelID, name: Brain.private.displayName, contextWindow: contextWindow,
                    model: LocalRuntimeLanguageModel(runtime: runtime))
            ])
    }
}

/// A ``LocalModelRuntime`` as a Foundation Models `LanguageModel`, for the kit's in-process provider.
struct LocalRuntimeLanguageModel: LanguageModel {
    typealias Executor = LocalRuntimeExecutor

    let runtime: any LocalModelRuntime

    // Tool calling is declared because every Turn offers the Reader's tools; the runtime calls none of them yet (#95).
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling]) }
    var executorConfiguration: LocalRuntimeExecutor.Configuration { LocalRuntimeExecutor.Configuration() }
}

/// Runs one Foundation Models request on the model's runtime.
struct LocalRuntimeExecutor: LanguageModelExecutor {
    /// Nothing to configure: the runtime comes with each request's model.
    struct Configuration: Hashable, Sendable {}

    init(configuration: Configuration) throws {}

    func respond(
        to request: LanguageModelExecutorGenerationRequest, model: LocalRuntimeLanguageModel,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        let prompt = Self.prompt(from: request.transcript, maxOutputTokens: request.generationOptions.maximumResponseTokens)
        for try await event in model.runtime.generate(prompt) {
            try Task.checkCancellation()
            switch event {
            case .text(let text):
                await channel.send(.response(action: .appendText(text, tokenCount: 1)))
            case .reasoning(let text):
                await channel.send(.reasoning(action: .appendText(text, tokenCount: 1)))
            case .usage(let usage):
                await channel.send(
                    .response(
                        action: .updateUsage(
                            input: .init(totalTokenCount: usage.inputTokens, cachedTokenCount: 0),
                            output: .init(totalTokenCount: usage.outputTokens, reasoningTokenCount: 0))))
            }
        }
    }

    /// The transcript as a ``LocalPrompt``: instructions joined into the system text, prompts and responses as the
    /// conversation. Tool calls and outputs are not offered to Private yet (#95), so none appear.
    static func prompt(from transcript: Transcript, maxOutputTokens: Int?) -> LocalPrompt {
        var instructions: [String] = []
        var messages: [LocalMessage] = []
        for entry in transcript {
            switch entry {
            case .instructions(let value): instructions.append(text(of: value.segments))
            case .prompt(let value): messages.append(.user(text(of: value.segments)))
            case .response(let value): messages.append(.assistant(text(of: value.segments)))
            default: continue
            }
        }
        return LocalPrompt(
            instructions: instructions.filter { !$0.isEmpty }.joined(separator: "\n\n"), messages: messages,
            maxOutputTokens: maxOutputTokens)
    }

    private static func text(of segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment in
            if case .text(let text) = segment { return text.content }
            return nil
        }.joined()
    }
}
