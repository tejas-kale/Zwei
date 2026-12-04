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

    private func loadedContainer() async throws -> ModelContainer {
        if let container { return container }
        if let loading { return try await loading.value }
        let folder = folder
        let task = Task {
            do {
                return try await loadModelContainer(from: folder, using: TransformersTokenizerLoader())
            } catch {
                throw LocalModelError("The local model could not be loaded: \(error)")
            }
        }
        loading = task
        defer { loading = nil }
        let loaded = try await task.value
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
            case .assistant: chat.append(.assistant(message.text))
            }
        }
        let input = try await container.prepare(
            input: UserInput(chat: chat, additionalContext: ["enable_thinking": thinking]))
        let parameters = GenerateParameters(maxTokens: prompt.maxOutputTokens ?? maxOutputTokens)
        let stream = try await container.generate(input: input, parameters: parameters)
        for await event in stream {
            try Task.checkCancellation()
            switch event {
            case .chunk(let text): emit(.text(text))
            case .reasoning(let text): emit(.reasoning(text))
            case .info(let info):
                emit(.usage(LocalTokenUsage(inputTokens: info.promptTokenCount, outputTokens: info.generationTokenCount)))
            case .toolCall, .rejectedToolCall:
                // Private Turns offer no tools yet (#95): a call is a malformed reply.
                throw LocalModelError("The local model asked for a tool, which Private Turns don't offer yet")
            default: continue
            }
        }
        try Task.checkCancellation()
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
