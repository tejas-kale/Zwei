import CryptoKit
import Foundation

/// Where this device's Private model is in its life: `notDownloaded → downloading(progress) → downloaded`, with
/// `failed(reason)` when a download stops short.
public enum LocalModelState: Sendable, Hashable {
    case notDownloaded
    case downloading(LocalDownloadProgress)
    /// The weights are on the device and verified; `bytes` is the space they take.
    case downloaded(bytes: Int64)
    /// The download stopped; Retry resumes it.
    case failed(LocalModelFailure)
}

/// How far a download has got, across all of the model's files.
public struct LocalDownloadProgress: Sendable, Hashable {
    public var receivedBytes: Int64
    public var totalBytes: Int64

    public init(receivedBytes: Int64, totalBytes: Int64) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
    }

    /// From 0 to 1.
    public var fraction: Double { totalBytes > 0 ? min(1, Double(receivedBytes) / Double(totalBytes)) : 0 }
}

/// Why a download stopped.
public enum LocalModelFailure: Sendable, Hashable {
    /// The device lacks the free space the rest of the download needs.
    case insufficientSpace(needed: Int64, available: Int64)
    /// A downloaded file didn't match the size or hash the repository publishes; it was discarded.
    case verificationFailed(file: String)
    /// The connection or the server failed.
    case downloadFailed(String)

    /// The reason in a sentence, for Settings.
    public var message: String {
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        switch self {
        case .insufficientSpace(let needed, let available):
            return "Not enough free storage: the download needs \(format(needed)) and \(format(available)) is free."
        case .verificationFailed(let file):
            return "\(file) didn't match the published checksum, so it was discarded."
        case .downloadFailed(let reason):
            return "The download stopped: \(reason)"
        }
    }
}

/// Gets this device's Private model onto the device and off it again: downloads from a ``LocalModelDownloader``,
/// resumes partial files, checks free space first, verifies every file against the repository's published size and
/// hash, keeps the folder out of backups, and deletes it on request.
///
/// The folder holds the files under their repository paths, `<path>.partial` while one is arriving, and a manifest
/// written last: the model counts as downloaded only once the manifest is there.
@MainActor
public final class LocalModelManager {
    public private(set) var state: LocalModelState {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    /// Called on every change of ``state``.
    public var onStateChange: ((LocalModelState) -> Void)?

    public let repository: LocalModelRepository
    /// Where the weights live; the runtime loads them from here.
    public let folder: URL

    private let downloader: any LocalModelDownloader
    private let safetyMargin: Int64
    private let freeSpace: @Sendable (URL) throws -> Int64
    private var running: Task<Void, Never>?
    /// The bytes of each file on disk during a download, and the download's total.
    private var received: [String: Int64] = [:]
    private var totalBytes: Int64 = 0

    private nonisolated static let manifestName = ".zwei-manifest.json"

    /// - Parameters:
    ///   - safetyMargin: Free space to leave on top of the download itself.
    ///   - freeSpace: The space available on the volume holding a URL (the system's figure by default).
    public init(
        repository: LocalModelRepository, folder: URL, downloader: any LocalModelDownloader,
        safetyMargin: Int64 = 1_000_000_000,
        freeSpace: @escaping @Sendable (URL) throws -> Int64 = LocalModelManager.volumeFreeSpace
    ) {
        self.repository = repository
        self.folder = folder
        self.downloader = downloader
        self.safetyMargin = safetyMargin
        self.freeSpace = freeSpace
        state = Self.installedBytes(in: folder, repository: repository).map { .downloaded(bytes: $0) } ?? .notDownloaded
    }

    /// This device's manager: its Private model, from Hugging Face, into ``LocalModelFolder/standard()``.
    public static func standard(
        downloader: any LocalModelDownloader = HuggingFaceDownloader()
    ) throws -> LocalModelManager {
        LocalModelManager(repository: .private, folder: try LocalModelFolder.standard().url, downloader: downloader)
    }

    /// Whether the weights are downloaded and verified: what the Private toggle needs.
    public var isModelAvailable: Bool {
        if case .downloaded = state { return true }
        return false
    }

    /// Downloads the model, resuming whatever is already on disk, and returns when it is downloaded, has failed or
    /// was cancelled. Does nothing while a download runs or once downloaded.
    public func download() async {
        if let running {
            await running.value
            return
        }
        if isModelAvailable { return }
        let task = Task { await self.run() }
        running = task
        await task.value
        running = nil
    }

    /// Stops a download in progress and discards what it fetched.
    public func cancel() async {
        guard let running else { return }
        running.cancel()
        await running.value
        try? FileManager.default.removeItem(at: folder)
        state = .notDownloaded
    }

    /// Deletes the downloaded model (or any partial download) and returns the bytes freed.
    @discardableResult
    public func delete() async -> Int64 {
        if running != nil { await cancel() }
        let freed = Self.bytesOnDisk(in: folder)
        try? FileManager.default.removeItem(at: folder)
        state = .notDownloaded
        return freed
    }

    // MARK: Downloading

    private func run() async {
        state = .downloading(LocalDownloadProgress(receivedBytes: 0, totalBytes: repository.approximateBytes))
        do {
            let files = try await downloader.files(of: repository).filter { repository.needs($0.path) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.excludeFromBackup(folder)

            let total = files.reduce(Int64(0)) { $0 + $1.size }
            totalBytes = total
            received = [:]
            for file in files { received[file.path] = existingBytes(of: file) }
            let have = received.values.reduce(0, +)
            let needed = total - have
            let available = try freeSpace(folder)
            guard available >= needed + safetyMargin else {
                state = .failed(.insufficientSpace(needed: needed + safetyMargin, available: available))
                return
            }
            state = .downloading(LocalDownloadProgress(receivedBytes: have, totalBytes: total))

            for file in files where !exists(file) {
                let partial = partialURL(of: file)
                try FileManager.default.createDirectory(
                    at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
                let offset = received[file.path] ?? 0
                let path = file.path
                try await downloader.download(
                    file, of: repository, from: offset, appendingTo: partial,
                    progress: { bytes in Task { @MainActor [weak self] in self?.record(bytes, of: path) } })
                try Task.checkCancellation()

                guard try await Self.verify(partial, against: file) else {
                    try? FileManager.default.removeItem(at: partial)
                    state = .failed(.verificationFailed(file: file.path))
                    return
                }
                let destination = folder.appendingPathComponent(file.path)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: partial, to: destination)
                try Self.excludeFromBackup(destination)
                record(file.size, of: file.path)
            }

            let manifest = Manifest(repository: repository, files: files)
            try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(Self.manifestName))
            state = .downloaded(bytes: total)
        } catch {
            // Cancelling sets the state itself.
            if Task.isCancelled || error is CancellationError { return }
            state = .failed(.downloadFailed(Self.describe(error)))
        }
    }

    /// Notes that `bytes` of a file are on disk. Reports hop to the main actor and may arrive late, so a file's count
    /// only grows and the bar never moves backwards.
    private func record(_ bytes: Int64, of path: String) {
        guard case .downloading = state, bytes > received[path] ?? 0 else { return }
        received[path] = bytes
        state = .downloading(
            LocalDownloadProgress(receivedBytes: received.values.reduce(0, +), totalBytes: totalBytes))
    }

    private func exists(_ file: LocalModelFile) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(file.path).path)
    }

    private func partialURL(of file: LocalModelFile) -> URL {
        folder.appendingPathComponent(file.path + ".partial")
    }

    /// The bytes of `file` already on disk: all of them when the verified file is there, else the partial file's
    /// length (discarded when longer than the file can be).
    private func existingBytes(of file: LocalModelFile) -> Int64 {
        let complete = folder.appendingPathComponent(file.path)
        if Self.size(of: complete) == file.size { return file.size }
        let partial = partialURL(of: file)
        let size = Self.size(of: partial) ?? 0
        if size > file.size {
            try? FileManager.default.removeItem(at: partial)
            return 0
        }
        return size
    }

    private nonisolated static func describe(_ error: any Error) -> String {
        if let error = error as? URLError { return error.localizedDescription }
        return String(describing: error)
    }

    // MARK: Files

    private struct Manifest: Codable {
        var repository: LocalModelRepository
        var files: [LocalModelFile]
    }

    /// The model's size when `folder` holds a complete download of `repository`: the manifest is there, for this
    /// repository and revision, and every file it lists is present at its size.
    private nonisolated static func installedBytes(in folder: URL, repository: LocalModelRepository) -> Int64? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
            let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
            manifest.repository.modelID == repository.modelID, manifest.repository.revision == repository.revision,
            manifest.files.allSatisfy({ size(of: folder.appendingPathComponent($0.path)) == $0.size })
        else { return nil }
        return manifest.files.reduce(0) { $0 + $1.size }
    }

    private nonisolated static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private nonisolated static func bytesOnDisk(in folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private nonisolated static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = url
        try url.setResourceValues(values)
    }

    /// Checks a file's size, then its SHA-256 (LFS files) or git blob id (small files), off the main actor.
    private nonisolated static func verify(_ url: URL, against file: LocalModelFile) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            guard size(of: url) == file.size else { return false }
            if let sha256 = file.sha256 {
                var hasher = SHA256()
                try stream(url) { hasher.update(data: $0) }
                return hex(hasher.finalize()) == sha256.lowercased()
            }
            if let blob = file.gitBlobID {
                var hasher = Insecure.SHA1()
                hasher.update(data: Data("blob \(file.size)\0".utf8))
                try stream(url) { hasher.update(data: $0) }
                return hex(hasher.finalize()) == blob.lowercased()
            }
            return true
        }.value
    }

    private nonisolated static func stream(_ url: URL, _ body: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            body(chunk)
        }
    }

    private nonisolated static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The space the system will let a user-requested download use on the volume holding `url`.
    public nonisolated static func volumeFreeSpace(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? 0
    }
}
