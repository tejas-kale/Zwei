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

    // The runtime renders the Turn's tools in the model's own format and passes its calls back (#97).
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
        let tools = request.enabledToolDefinitions.map(Self.tool)
        let prompt = Self.prompt(
            from: request.transcript, tools: tools, maxOutputTokens: request.generationOptions.maximumResponseTokens)
        for try await event in model.runtime.generate(prompt) {
            try Task.checkCancellation()
            switch event {
            case .text(let text):
                await channel.send(.response(action: .appendText(text, tokenCount: 1)))
            case .reasoning(let text):
                await channel.send(.reasoning(action: .appendText(text, tokenCount: 1)))
            case .toolCall(let call):
                // A malformed call fails the request before it reaches the session, so it runs no tool (and no Write).
                try Self.validate(call, offered: tools)
                await channel.send(
                    .toolCalls(
                        action: .toolCall(
                            id: call.id, name: call.name, action: .appendArguments(call.argumentsJSON, tokenCount: 1))))
            case .usage(let usage):
                await channel.send(
                    .response(
                        action: .updateUsage(
                            input: .init(totalTokenCount: usage.inputTokens, cachedTokenCount: 0),
                            output: .init(totalTokenCount: usage.outputTokens, reasoningTokenCount: 0))))
            }
        }
    }

    /// The transcript as a ``LocalPrompt``: instructions joined into the system text; prompts, responses, tool calls
    /// and tool outputs as the conversation. A response's tool calls join it as one assistant message, as chat
    /// templates expect.
    static func prompt(from transcript: Transcript, tools: [LocalToolDefinition] = [], maxOutputTokens: Int?)
        -> LocalPrompt
    {
        var instructions: [String] = []
        var messages: [LocalMessage] = []
        for entry in transcript {
            switch entry {
            case .instructions(let value): instructions.append(text(of: value.segments))
            case .prompt(let value):
                // After tool results the session continues from an empty prompt: the model carries on from the
                // results, so it gets no empty user message.
                let prompt = text(of: value.segments)
                if !prompt.isEmpty { messages.append(.user(prompt)) }
            case .response(let value): messages.append(.assistant(text(of: value.segments)))
            case .toolCalls(let calls):
                let made = calls.map { LocalToolCall(id: $0.id, name: $0.toolName, argumentsJSON: $0.arguments.jsonString) }
                if let last = messages.last, last.role == .assistant, last.toolCalls.isEmpty {
                    messages[messages.count - 1].toolCalls = made
                } else {
                    messages.append(.assistant("", toolCalls: made))
                }
            case .toolOutput(let output):
                messages.append(.tool(text(of: output.segments), callID: output.id, name: output.toolName))
            default: continue
            }
        }
        return LocalPrompt(
            instructions: instructions.filter { !$0.isEmpty }.joined(separator: "\n\n"), messages: messages,
            tools: tools, maxOutputTokens: maxOutputTokens)
    }

    /// A Foundation Models tool definition as the runtime takes it: its parameters as JSON Schema text.
    static func tool(_ definition: Transcript.ToolDefinition) -> LocalToolDefinition {
        let schema = (try? JSONEncoder().encode(definition.parameters)).map { String(decoding: $0, as: UTF8.self) }
        return LocalToolDefinition(
            name: definition.name, description: definition.description, parametersJSON: schema ?? "{}")
    }

    /// Throws unless `call` names an offered tool and its arguments are a JSON object: anything else is a malformed
    /// reply, which fails the Turn as a provider error. This is Zwei's one check, for every runtime: mlx-swift-lm's
    /// parser also rejects undeclared tools (it needs the specs to normalise arguments), and Foundation Models would
    /// reject the call too, but only as an unreadable "ParsingError".
    static func validate(_ call: LocalToolCall, offered tools: [LocalToolDefinition]) throws {
        guard tools.contains(where: { $0.name == call.name }) else {
            throw LocalModelError("The local model called a tool it wasn't offered: \(call.name)")
        }
        let arguments = try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))
        guard arguments is [String: Any] else {
            throw LocalModelError("The local model's call to \(call.name) had malformed arguments")
        }
    }

    private static func text(of segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment in
            if case .text(let text) = segment { return text.content }
            return nil
        }.joined()
    }
}
