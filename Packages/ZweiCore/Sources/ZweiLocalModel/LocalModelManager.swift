import CryptoKit
import Foundation
import Network
import Synchronization
import ZweiDomain

/// Where this device's Private model is in its life: `notDownloaded → downloading(progress) → downloaded`, then
/// `downloaded → loading → loaded` and back to `downloaded` when unloaded, with `failed(reason)` when a download stops
/// short or a load fails.
public enum LocalModelState: Sendable, Hashable {
    case notDownloaded
    case downloading(LocalDownloadProgress)
    /// The weights are on the device and verified, not in memory; `bytes` is the space they take.
    case downloaded(bytes: Int64)
    /// The weights are being read into memory ("warming up").
    case loading(bytes: Int64)
    /// The weights are in memory, ready to reply.
    case loaded(bytes: Int64)
    /// The download stopped (Retry resumes it), or the weights failed to load (the next load tries again).
    case failed(LocalModelFailure)

    /// The downloaded weights' size, while they are on the device.
    public var downloadedBytes: Int64? {
        switch self {
        case .downloaded(let bytes), .loading(let bytes), .loaded(let bytes): bytes
        default: nil
        }
    }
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
    /// The device isn't on Wi-Fi, and this device downloads its model only on Wi-Fi (the iPhone).
    case wifiRequired
    /// The downloaded weights couldn't be read into memory (not enough memory, missing or damaged files).
    case loadFailed(String)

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
        case .wifiRequired:
            return "Connect to Wi-Fi to download the local model; it doesn't download over mobile data."
        case .loadFailed(let reason):
            return "\(ReplyFailure.localModelLoadFailedPrefix): \(reason)"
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

    // Loading
    private let loader: (any LocalModelLoader)?
    private let clock: any Clock<Duration>
    private let idleTimeout: Duration
    private var loadingTask: Task<Void, any Error>?
    private var idleTimer: Task<Void, Never>?
    /// Private calls running now; the idle countdown starts when the last one ends.
    private var callsInFlight = 0

    // The device's rules
    private let requiresWiFi: Bool
    private let isOnWiFi: @Sendable () async -> Bool
    private let unloadsInBackground: Bool

    /// How long the model stays in memory without a Private Turn before it is unloaded.
    public nonisolated static let defaultIdleTimeout: Duration = .seconds(15 * 60)
    /// Ends a load failure's error, so the failed reply says where to look.
    private nonisolated static let settingsPointer = ". Check the Local model in Settings."

    /// - Parameters:
    ///   - safetyMargin: Free space to leave on top of the download itself.
    ///   - freeSpace: The space available on the volume holding a URL (the system's figure by default).
    ///   - loader: Reads the downloaded weights into memory and frees them (the device's runtime).
    ///   - clock: Times the idle unload.
    ///   - idleTimeout: How long the model stays loaded with no Private call.
    ///   - requiresWiFi: Download only on Wi-Fi (the iPhone).
    ///   - isOnWiFi: Whether the device is on Wi-Fi now, not mobile data or a Low Data network.
    ///   - unloadsInBackground: Unload when the app goes to the background (the iPhone).
    public init(
        repository: LocalModelRepository, folder: URL, downloader: any LocalModelDownloader,
        safetyMargin: Int64 = 1_000_000_000,
        freeSpace: @escaping @Sendable (URL) throws -> Int64 = LocalModelManager.volumeFreeSpace,
        loader: (any LocalModelLoader)? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        idleTimeout: Duration = LocalModelManager.defaultIdleTimeout,
        requiresWiFi: Bool = LocalModelManager.defaultRequiresWiFi,
        isOnWiFi: @escaping @Sendable () async -> Bool = LocalModelManager.currentlyOnWiFi,
        unloadsInBackground: Bool = LocalModelManager.defaultUnloadsInBackground
    ) {
        self.requiresWiFi = requiresWiFi
        self.isOnWiFi = isOnWiFi
        self.unloadsInBackground = unloadsInBackground
        self.repository = repository
        self.folder = folder
        self.downloader = downloader
        self.safetyMargin = safetyMargin
        self.freeSpace = freeSpace
        self.loader = loader
        self.clock = clock
        self.idleTimeout = idleTimeout
        state = Self.installedBytes(in: folder, repository: repository).map { .downloaded(bytes: $0) } ?? .notDownloaded
    }

    /// This device's manager: its Private model, from Hugging Face, into ``LocalModelFolder/standard()``, loaded by
    /// `loader`.
    public static func standard(
        downloader: any LocalModelDownloader = HuggingFaceDownloader.standard, loader: (any LocalModelLoader)? = nil
    ) throws -> LocalModelManager {
        LocalModelManager(
            repository: .private, folder: try LocalModelFolder.standard().url, downloader: downloader, loader: loader)
    }

    /// Whether the weights are downloaded and verified: what the Private toggle needs. Still true after a failed
    /// load, so the next send can try again.
    public var isModelAvailable: Bool {
        if state.downloadedBytes != nil { return true }
        if case .failed(.loadFailed) = state { return true }
        return false
    }

    // MARK: Loading

    /// Starts reading the weights into memory ("warming up"), as Private is switched on. A send meanwhile waits for
    /// the load (``prepareForCall()``).
    public func warmUp() {
        guard isModelAvailable, let task = startLoading() else { return }
        Task { try? await task.value }
    }

    /// Loads the weights if they aren't in memory, joining a load already under way. Throws the load's failure,
    /// which also becomes ``state``.
    public func load() async throws {
        try await startLoading()?.value
    }

    /// Starts a load (``state`` becomes `loading` at once), or returns the one under way; `nil` when loaded.
    private func startLoading() -> Task<Void, any Error>? {
        if case .loaded = state { return nil }
        if let loadingTask { return loadingTask }
        let loader = loader
        let bytes = Self.installedBytes(in: folder, repository: repository)
        if let bytes { state = .loading(bytes: bytes) }
        let task = Task {
            // A cancelled load was already let go by ``unload()``; a newer one may be under way.
            defer { if !Task.isCancelled { self.loadingTask = nil } }
            guard let loader, let bytes else {
                let failure = LocalModelFailure.loadFailed("its files are missing")
                self.state = .failed(failure)
                throw LocalModelError(failure.message + Self.settingsPointer)
            }
            do {
                try await loader.load()
                if Task.isCancelled {
                    // Unloaded while loading: don't keep what the load read in.
                    await loader.unload()
                    throw CancellationError()
                }
                self.state = .loaded(bytes: bytes)
                self.restartIdleTimer()
            } catch where Task.isCancelled {
                // ``unload()`` set the state.
                throw LocalModelError("The local model was unloaded before it finished loading.")
            } catch {
                let failure = LocalModelFailure.loadFailed(Self.describe(error))
                self.state = .failed(failure)
                throw LocalModelError(failure.message + Self.settingsPointer)
            }
        }
        loadingTask = task
        return task
    }

    /// Frees the weights' memory now, as Private is switched off.
    public func unload() async {
        idleTimer?.cancel()
        idleTimer = nil
        loadingTask?.cancel()
        loadingTask = nil
        let wasInMemory: Bool
        switch state {
        case .loading, .loaded: wasInMemory = true
        default: wasInMemory = false
        }
        guard wasInMemory, let loader else { return }
        await loader.unload()
        state = Self.installedBytes(in: folder, repository: repository).map { .downloaded(bytes: $0) } ?? .notDownloaded
    }

    /// Frees the weights' memory as the app goes to the background, on a device that does so (the iPhone, so iOS
    /// doesn't end Zwei for its memory). The next Private send reloads them.
    public func enteredBackground() async {
        guard unloadsInBackground else { return }
        await unload()
    }

    /// Readies the model for one Private call: loads it (silently, if the idle unload took it out) and holds off the
    /// idle unload until ``callFinished()``.
    public func prepareForCall() async throws {
        callsInFlight += 1
        idleTimer?.cancel()
        idleTimer = nil
        do {
            try await load()
        } catch {
            callFinished()
            throw error
        }
    }

    /// Marks a Private call as over; the idle countdown starts once none is running.
    public func callFinished() {
        callsInFlight = max(0, callsInFlight - 1)
        restartIdleTimer()
    }

    private func restartIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
        guard callsInFlight == 0, case .loaded = state else { return }
        let clock = clock
        let timeout = idleTimeout
        idleTimer = Task { [weak self] in
            do { try await clock.sleep(for: timeout) } catch { return }
            await self?.unloadWhenIdle()
        }
    }

    private func unloadWhenIdle() async {
        guard callsInFlight == 0 else { return }
        await unload()
    }

    /// Downloads the model, resuming whatever is already on disk, and returns when it is downloaded, has failed or
    /// was cancelled. Does nothing while a download runs or once downloaded.
    public func download() async {
        if let running {
            await running.value
            return
        }
        if case .failed(.loadFailed) = state {
            // The weights failed to load: still there means downloaded (the next load tries again), else fetch them.
            if let bytes = Self.installedBytes(in: folder, repository: repository) {
                state = .downloaded(bytes: bytes)
                return
            }
            state = .notDownloaded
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
        await unload()
        let freed = Self.bytesOnDisk(in: folder)
        try? FileManager.default.removeItem(at: folder)
        state = .notDownloaded
        return freed
    }

    // MARK: Downloading

    private func run() async {
        if requiresWiFi, await !isOnWiFi() {
            state = .failed(.wifiRequired)
            return
        }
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

    /// Whether this device downloads its model only on Wi-Fi: the iPhone does, the Mac doesn't.
    public nonisolated static var defaultRequiresWiFi: Bool {
        #if os(macOS)
            false
        #else
            true
        #endif
    }

    /// Whether this device unloads the model in the background: the iPhone does; the Mac unloads after idling.
    public nonisolated static var defaultUnloadsInBackground: Bool {
        #if os(macOS)
            false
        #else
            true
        #endif
    }

    /// Whether the device is on Wi-Fi now, and not on mobile data (a personal hotspot counts as mobile data) or a
    /// Low Data network.
    public nonisolated static func currentlyOnWiFi() async -> Bool {
        let monitor = NWPathMonitor()
        let waiting = Mutex<CheckedContinuation<NWPath, Never>?>(nil)
        let path = await withCheckedContinuation { continuation in
            waiting.withLock { $0 = continuation }
            monitor.pathUpdateHandler = { path in
                let continuation = waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }
                continuation?.resume(returning: path)
            }
            monitor.start(queue: DispatchQueue(label: "zwei.local-model.wifi-check"))
        }
        monitor.cancel()
        return path.status == .satisfied && path.usesInterfaceType(.wifi) && !path.isExpensive && !path.isConstrained
    }

    /// The space the system will let a user-requested download use on the volume holding `url`.
    public nonisolated static func volumeFreeSpace(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? 0
    }
}
