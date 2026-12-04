import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers
import ZweiLocalModel

/// The Private Brain's engine on a real device: MLX Swift (mlx-swift-lm) running whatever model is in a weights
/// folder, in process. Model-agnostic: it loads any architecture mlx-swift-lm supports from the folder's
/// `config.json`, and renders prompts with the model's own chat template.
///
/// The only Zwei code that imports MLX. It cannot run under `swift test` (SwiftPM cannot build MLX's Metal
/// shaders) or in the iOS Simulator; build the app with `xcodebuild` and run it on a Mac or an iPhone.
public actor MLXLocalModelRuntime: LocalModelRuntime {
    private let folder: URL
    private let thinking: Bool
    private let maxOutputTokens: Int
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, any Error>?
    /// Counts unloads, so a load that finishes after one knows to drop what it read.
    private var unloads = 0

    /// - Parameters:
    ///   - folder: The weights folder (``LocalModelFolder/url``).
    ///   - thinking: Whether the model reasons before answering, through its chat template's `enable_thinking`
    ///     (on for the Mac's model, off for the iPhone's).
    ///   - maxOutputTokens: The default cap on a reply's tokens, when the prompt sets none.
    public init(folder: URL, thinking: Bool, maxOutputTokens: Int = 8_192) {
        self.folder = folder
        self.thinking = thinking
        self.maxOutputTokens = maxOutputTokens
    }

    public func load() async throws {
        _ = try await loadedContainer()
    }

    public func unload() async {
        unloads += 1
        loading?.cancel()
        loading = nil
        container = nil
        MLX.Memory.clearCache()
    }

    public nonisolated func generate(_ prompt: LocalPrompt) -> AsyncThrowingStream<LocalGenerationEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(prompt) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The loaded model, loading it (or joining the load under way) when needed. A load that ends after an
    /// ``unload()`` is discarded rather than kept, and leaves a newer load alone.
    private func loadedContainer() async throws -> ModelContainer {
        if let container { return container }
        let generation = unloads
        let task: Task<ModelContainer, any Error>
        if let loading {
            task = loading
        } else {
            let folder = folder
            task = Task {
                do {
                    return try await loadModelContainer(from: folder, using: TransformersTokenizerLoader())
                } catch {
                    throw LocalModelError("The local model could not be loaded: \(error)")
                }
            }
            loading = task
        }
        let result = await task.result
        guard generation == unloads else {
            throw LocalModelError("The local model was unloaded before it finished loading.")
        }
        if loading == task { loading = nil }
        let loaded = try result.get()
        container = loaded
        return loaded
    }

    private func run(_ prompt: LocalPrompt, emit: @Sendable (LocalGenerationEvent) -> Void) async throws {
        let container = try await loadedContainer()
        var chat: [Chat.Message] = []
        if !prompt.instructions.isEmpty { chat.append(.system(prompt.instructions)) }
        for message in prompt.messages {
            switch message.role {
            case .user: chat.append(.user(message.text))
            case .assistant:
                let calls = message.toolCalls.map(Self.toolCall)
                chat.append(.assistant(message.text, toolCalls: calls.isEmpty ? nil : calls))
            case .tool: chat.append(.tool(message.text, id: message.toolCallID, name: message.toolName))
            }
        }
        // The model's own chat template renders the tools, and mlx-swift-lm parses its calls back in the model's own
        // format (Qwen3.5: `.qwen35`), checking each against these specs.
        let tools: [ToolSpec]? = prompt.tools.isEmpty ? nil : prompt.tools.map(Self.toolSpec)
        let input = try await container.prepare(
            input: UserInput(chat: chat, tools: tools, additionalContext: ["enable_thinking": thinking]))
        let parameters = GenerateParameters(maxTokens: prompt.maxOutputTokens ?? maxOutputTokens)
        let stream = try await container.generate(input: input, parameters: parameters, tools: tools)
        for await event in stream {
            try Task.checkCancellation()
            switch event {
            case .chunk(let text): emit(.text(text))
            case .reasoning(let text): emit(.reasoning(text))
            case .toolCall(let call): emit(.toolCall(Self.localToolCall(call)))
            case .rejectedToolCall(let rejection):
                // A call the parser couldn't read, or one naming an unoffered tool: a malformed reply.
                throw LocalModelError(
                    "The local model made a malformed tool call\(rejection.toolName.map { " to \($0)" } ?? ""): "
                        + "\(rejection.reason.rawValue)")
            case .info(let info):
                emit(.usage(LocalTokenUsage(inputTokens: info.promptTokenCount, outputTokens: info.generationTokenCount)))
            default: continue
            }
        }
        try Task.checkCancellation()
    }

    /// A tool as mlx-swift-lm's (OpenAI-style) function spec.
    static func toolSpec(_ tool: LocalToolDefinition) -> ToolSpec {
        let empty: [String: any Sendable] = ["type": "object", "properties": [String: any Sendable]()]
        let parameters: any Sendable =
            (try? JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8))).map { sendable($0) } ?? empty
        let function: [String: any Sendable] = [
            "name": tool.name, "description": tool.description, "parameters": parameters,
        ]
        return ["type": "function", "function": function]
    }

    /// An earlier call, for the chat template to replay.
    static func toolCall(_ call: LocalToolCall) -> ToolCall {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
        return ToolCall(
            function: ToolCall.Function(name: call.name, arguments: (arguments ?? [:]).mapValues(JSONValue.from)),
            id: call.id)
    }

    /// A parsed call as Zwei's; it gets an id when the model's format has none.
    static func localToolCall(_ call: ToolCall) -> LocalToolCall {
        let arguments = call.function.arguments.mapValues(\.anyValue)
        let data = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data("{}".utf8)
        return LocalToolCall(
            id: call.id ?? "call-\(UUID().uuidString)", name: call.function.name,
            argumentsJSON: String(decoding: data, as: UTF8.self))
    }

    /// A JSONSerialization value as the `any Sendable` tree mlx-swift-lm's specs hold.
    private static func sendable(_ value: Any) -> any Sendable {
        switch value {
        case let object as [String: Any]: return object.mapValues(sendable)
        case let array as [Any]: return array.map(sendable)
        case let string as String: return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            if number.doubleValue == Double(number.intValue) { return number.intValue }
            return number.doubleValue
        default: return String(describing: value)
        }
    }
}

/// Loads a weights folder's tokenizer with swift-transformers, adapted to mlx-swift-lm's protocol (what the
/// `#huggingFaceTokenizerLoader()` macro expands to, without the macro package).
struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(try await Tokenizers.AutoTokenizer.from(modelFolder: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
