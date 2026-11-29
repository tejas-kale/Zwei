import Darwin
import Foundation
import MLXHuggingFace
import MLXLMCommon
import MLXVLM
import Observation
import Tokenizers
import ZweiDomain
#if canImport(MLX)
    import MLX
#endif
#if os(iOS)
    import UIKit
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
            from: ResumableHubDownloader(),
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
        if let dir = try? ResumableHubDownloader.modelDirectory(for: spec.huggingFaceID) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    nonisolated func stream(
        model: ModelID,
        systemPrompt: String,
        messages: [LocalChatTurn],
        tools: [LocalToolSpec]
    ) -> AsyncThrowingStream<LocalStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let loaded = try await self.requireContainer()
                    var chat: [Chat.Message] = [.system(systemPrompt)]
                    for turn in messages {
                        switch turn.role {
                        case .user:
                            chat.append(.user(turn.text))
                        case .assistant:
                            chat.append(.assistant(turn.text))
                        case .tool(let name):
                            chat.append(Chat.Message(role: .tool, content: "[\(name)]\n\(turn.text)"))
                        }
                    }
                    let toolSpecs: [ToolSpec]? =
                        tools.isEmpty
                        ? nil
                        : tools.map { spec in
                            var properties: [String: any Sendable] = [:]
                            for (paramName, paramDesc) in spec.parameters {
                                properties[paramName] = [
                                    "type": "string",
                                    "description": paramDesc,
                                ] as [String: any Sendable]
                            }
                            return [
                                "type": "function",
                                "function": [
                                    "name": spec.name,
                                    "description": spec.description,
                                    "parameters": [
                                        "type": "object",
                                        "properties": properties,
                                        "required": Array(spec.parameters.keys).sorted(),
                                    ] as [String: any Sendable],
                                ] as [String: any Sendable],
                            ]
                        }
                    let userInput = UserInput(chat: chat, tools: toolSpecs)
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
                        case .toolCall(let call):
                            var args: [String: String] = [:]
                            for (key, value) in call.function.arguments {
                                switch value {
                                case .string(let s): args[key] = s
                                case .int(let i): args[key] = String(i)
                                case .double(let d): args[key] = String(d)
                                case .bool(let b): args[key] = b ? "true" : "false"
                                default: break
                                }
                            }
                            continuation.yield(.toolCall(name: call.function.name, arguments: args))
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

/// Byte-level resumable Hugging Face model downloader.
///
/// Streams incoming chunks directly to `.incomplete` files on disk so interrupted downloads (Wi-Fi drop, app
/// backgrounding, or manual cancel) resume via HTTP `Range` requests from the exact byte offset already saved.
struct ResumableHubDownloader: MLXLMCommon.Downloader {
    private struct TreeEntry: Decodable {
        struct LFS: Decodable { let size: Int64 }
        let type: String
        let path: String
        let size: Int64?
        let lfs: LFS?

        var byteSize: Int64 { lfs?.size ?? size ?? 0 }
    }

    static func modelDirectory(for repoID: String) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support
            .appendingPathComponent("Zwei", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(repoID.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
    }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        let rev = revision ?? "main"
        let rootDir = try Self.modelDirectory(for: id)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        // If already complete on disk and caller does not demand latest, skip network entirely.
        if !useLatest, Self.hasCompleteLocalCopy(at: rootDir, matching: patterns) {
            let done = Progress(totalUnitCount: 1)
            done.completedUnitCount = 1
            progressHandler(done)
            return rootDir
        }

        let files = try await listMatchingFiles(repoID: id, revision: rev, patterns: patterns)
        let totalBytes = max(1, files.reduce(Int64(0)) { $0 + max($1.byteSize, 1) })
        let overall = Progress(totalUnitCount: totalBytes)

        // Seed progress with bytes already on disk (complete + partial `.incomplete` files).
        var completedBytes: Int64 = 0
        for file in files {
            let finalURL = rootDir.appendingPathComponent(file.path)
            let partialURL = rootDir.appendingPathComponent(file.path + ".incomplete")
            if let size = Self.fileSize(at: finalURL), file.byteSize == 0 || size == file.byteSize {
                completedBytes += max(file.byteSize, 1)
            } else if let partialSize = Self.fileSize(at: partialURL) {
                completedBytes += min(partialSize, file.byteSize > 0 ? file.byteSize : partialSize)
            }
        }
        overall.completedUnitCount = min(completedBytes, totalBytes)
        progressHandler(overall)

        for file in files {
            try Task.checkCancellation()
            let finalURL = rootDir.appendingPathComponent(file.path)
            if let size = Self.fileSize(at: finalURL), file.byteSize == 0 || size == file.byteSize {
                continue
            }
            let partialURL = rootDir.appendingPathComponent(file.path + ".incomplete")
            try FileManager.default.createDirectory(
                at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existingPartial = Self.fileSize(at: partialURL) ?? 0
            let baseCompleted = completedBytes - min(existingPartial, file.byteSize > 0 ? file.byteSize : existingPartial)

            try await downloadFileResumable(
                repoID: id,
                revision: rev,
                path: file.path,
                expectedSize: file.byteSize,
                partialURL: partialURL,
                finalURL: finalURL
            ) { fileBytesWritten in
                overall.completedUnitCount = min(baseCompleted + fileBytesWritten, totalBytes)
                progressHandler(overall)
            }
            completedBytes = baseCompleted + max(file.byteSize, 1)
            overall.completedUnitCount = min(completedBytes, totalBytes)
            progressHandler(overall)
        }

        return rootDir
    }

    private func listMatchingFiles(repoID: String, revision: String, patterns: [String]) async throws -> [TreeEntry] {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/\(revision)?recursive=true")
        else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let entries = try JSONDecoder().decode([TreeEntry].self, from: data)
        return entries.filter { entry in
            entry.type == "file" && Self.matches(path: entry.path, patterns: patterns)
        }
    }

    private func downloadFileResumable(
        repoID: String,
        revision: String,
        path: String,
        expectedSize: Int64,
        partialURL: URL,
        finalURL: URL,
        onFileProgress: @Sendable @escaping (Int64) -> Void
    ) async throws {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard let url = URL(string: "https://huggingface.co/\(repoID)/resolve/\(revision)/\(encodedPath)") else {
            throw URLError(.badURL)
        }

        let existingOffset = Self.fileSize(at: partialURL) ?? 0
        if expectedSize > 0, existingOffset == expectedSize {
            try Self.promote(partialURL: partialURL, to: finalURL)
            onFileProgress(expectedSize)
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if existingOffset > 0 {
            request.setValue("bytes=\(existingOffset)-", forHTTPHeaderField: "Range")
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.waitsForConnectivity = true

        let delegate = StreamingFileDelegate(
            partialURL: partialURL,
            initialOffset: existingOffset,
            onProgress: onFileProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await delegate.run(request: request, in: session)
        } onCancel: {
            delegate.cancel()
        }

        try Self.promote(partialURL: partialURL, to: finalURL)
    }

    private static func promote(partialURL: URL, to finalURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: finalURL.path) {
            try fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: partialURL, to: finalURL)
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }

    private static func hasCompleteLocalCopy(at rootDir: URL, matching patterns: [String]) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: rootDir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return false
        }
        var hasSafetensors = false
        var hasConfig = false
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension == "incomplete" { return false }
            let name = fileURL.lastPathComponent
            if name.hasSuffix(".safetensors") { hasSafetensors = true }
            if name == "config.json" { hasConfig = true }
        }
        return hasSafetensors && hasConfig
    }

    private static func matches(path: String, patterns: [String]) -> Bool {
        guard !patterns.isEmpty else { return true }
        let fileName = (path as NSString).lastPathComponent
        return patterns.contains { pattern in
            fnmatch(pattern, path, 0) == 0 || fnmatch(pattern, fileName, 0) == 0
        }
    }
}

/// Streams `URLSessionDataTask` chunks straight into an `.incomplete` file on disk so progress survives disconnects.
private final class StreamingFileDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partialURL: URL
    private let initialOffset: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var bytesWritten: Int64 = 0
    private var lastReported: Int64 = 0
    private var continuation: CheckedContinuation<Void, any Error>?
    private var task: URLSessionDataTask?
    private var responseError: (any Error)?

    init(partialURL: URL, initialOffset: Int64, onProgress: @Sendable @escaping (Int64) -> Void) {
        self.partialURL = partialURL
        self.initialOffset = initialOffset
        self.onProgress = onProgress
    }

    func run(request: URLRequest, in session: URLSession) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            let dataTask = session.dataTask(with: request)
            self.task = dataTask
            lock.unlock()
            dataTask.resume()
        }
    }

    func cancel() {
        lock.lock()
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            setError(URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            setError(
                NSError(
                    domain: "Zwei.ResumableHubDownloader", code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Hugging Face returned HTTP \(http.statusCode)."]))
            completionHandler(.cancel)
            return
        }

        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: partialURL.path) {
                fm.createFile(atPath: partialURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partialURL)
            if http.statusCode == 206 && initialOffset > 0 {
                try handle.seekToEnd()
                bytesWritten = initialOffset
            } else {
                try handle.truncate(atOffset: 0)
                bytesWritten = 0
            }
            lastReported = bytesWritten
            lock.lock()
            fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            setError(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let handle = fileHandle
        lock.unlock()
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            bytesWritten += Int64(data.count)
            if bytesWritten - lastReported >= 256 * 1024 {
                lastReported = bytesWritten
                onProgress(bytesWritten)
            }
        } catch {
            setError(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let handle = fileHandle
        fileHandle = nil
        let recordedError = responseError
        let cont = continuation
        continuation = nil
        lock.unlock()

        try? handle?.synchronize()
        try? handle?.close()
        onProgress(bytesWritten)

        if let recordedError {
            cont?.resume(throwing: recordedError)
        } else if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                cont?.resume(throwing: CancellationError())
            } else {
                cont?.resume(throwing: error)
            }
        } else {
            cont?.resume()
        }
    }

    private func setError(_ error: any Error) {
        lock.lock()
        if responseError == nil { responseError = error }
        lock.unlock()
    }
}
