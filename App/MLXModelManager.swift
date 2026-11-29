import Foundation
import HuggingFace
import MLXHuggingFace
import MLXLMCommon
import MLXVLM
import Observation
import Tokenizers
import ZweiDomain
#if canImport(MLX)
    import MLX
#endif

/// Download and lifecycle state of the platform's on-device Gemma 4 model.
enum LocalGemmaState: Equatable, Sendable {
    case notDownloaded
    case downloading(progress: Double)
    case loading
    case ready
    case failed(String)

    var isReady: Bool { self == .ready }
}

/// Platform-specific Gemma 4 MLX specification (E2B 4-bit on iOS, E4B 4-bit on macOS).
struct LocalGemmaSpec: Sendable, Equatable {
    let modelID: ModelID
    let huggingFaceID: String
    let displayName: String
    let approximateSize: String

    static var current: LocalGemmaSpec {
        #if os(iOS)
            LocalGemmaSpec(
                modelID: .gemma4E2B,
                huggingFaceID: "mlx-community/gemma-4-e2b-it-4bit",
                displayName: "Gemma 4 E2B",
                approximateSize: "~1.6 GB"
            )
        #else
            LocalGemmaSpec(
                modelID: .gemma4E4B,
                huggingFaceID: "mlx-community/gemma-4-e4b-it-4bit",
                displayName: "Gemma 4 E4B",
                approximateSize: "~3.2 GB"
            )
        #endif
    }
}

/// Manages downloading, caching, loading, and running Gemma 4 locally via MLX (`MLXVLM`).
actor MLXModelStore: LocalModelRunner {
    let spec: LocalGemmaSpec
    private var container: ModelContainer?
    private static let downloadedKeyPrefix = "zwei.localGemma.downloaded."

    init(spec: LocalGemmaSpec = .current) {
        self.spec = spec
    }

    var isMarkedDownloaded: Bool {
        UserDefaults.standard.bool(forKey: Self.downloadedKeyPrefix + spec.modelID.model)
    }

    func load(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        if container != nil { return }
        #if os(iOS) && canImport(MLX)
            // Keep MLX's GPU buffer cache modest on iOS to stay well inside jetsam memory limits.
            Memory.cacheLimit = 20 * 1024 * 1024
        #endif
        let configuration = ModelConfiguration(id: spec.huggingFaceID)
        let loaded = try await VLMModelFactory.shared.loadContainer(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: configuration,
            progress: LoadProgressHandlers(download: { progress in
                onProgress(progress.fractionCompleted)
            })
        )
        container = loaded
        UserDefaults.standard.set(true, forKey: Self.downloadedKeyPrefix + spec.modelID.model)
    }

    func unloadAndDelete() {
        container = nil
        UserDefaults.standard.removeObject(forKey: Self.downloadedKeyPrefix + spec.modelID.model)
        #if canImport(MLX)
            Memory.clearCache()
        #endif
        // Remove Hugging Face Hub cached repository for this model.
        if let repo = Repo.ID(rawValue: spec.huggingFaceID) {
            let repoDir = HubCache.default.repoDirectory(repo: repo, kind: .model)
            try? FileManager.default.removeItem(at: repoDir)
        }
    }

    nonisolated func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let loaded = try await self.requireContainer()
                    var chat: [Chat.Message] = [.system(systemPrompt)]
                    for turn in messages {
                        switch turn.role {
                        case .user: chat.append(.user(turn.text))
                        case .assistant: chat.append(.assistant(turn.text))
                        }
                    }
                    let userInput = UserInput(chat: chat)
                    let lmInput = try await loaded.prepare(input: userInput)
                    let parameters = GenerateParameters(maxTokens: 1024, temperature: 0.7)
                    let stream = try await loaded.generate(input: lmInput, parameters: parameters)
                    var tokensIn = 0
                    var tokensOut = 0
                    for await generation in stream {
                        try Task.checkCancellation()
                        switch generation {
                        case .chunk(let text):
                            if !text.isEmpty {
                                continuation.yield(.delta(text))
                            }
                        case .info(let info):
                            tokensIn = info.promptTokenCount
                            tokensOut = info.generationTokenCount
                        default:
                            break
                        }
                    }
                    continuation.yield(.completed(tokensIn: tokensIn, tokensOut: tokensOut))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func requireContainer() async throws -> ModelContainer {
        if let container { return container }
        try await load { _ in }
        guard let container else {
            throw NSError(
                domain: "Zwei.MLXModelStore", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(spec.displayName) failed to load."])
        }
        return container
    }
}
