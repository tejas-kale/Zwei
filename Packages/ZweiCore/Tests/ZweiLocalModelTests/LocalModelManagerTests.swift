import CryptoKit
import Foundation
import Synchronization
import Testing
import ZweiLocalModel

/// A fake Hugging Face: serves files from memory, records every request, and can drop the connection part-way,
/// corrupt a file, or hold a download open until released.
final class FakeDownloader: LocalModelDownloader {
    struct State {
        var dropAfter: [String: Int] = [:]
        var corrupted: Set<String> = []
        var requests: [(path: String, offset: Int64)] = []
        var holding = false
        var listings = 0
    }

    let contents: [String: Data]
    let listing: [LocalModelFile]
    let state = Mutex(State())

    init(_ contents: [String: String]) {
        let data = contents.mapValues { Data($0.utf8) }
        self.contents = data
        listing = data.keys.sorted().map { path in
            let data = data[path]!
            return LocalModelFile(
                path: path, size: Int64(data.count),
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
    }

    func files(of repository: LocalModelRepository) async throws -> [LocalModelFile] {
        state.withLock { $0.listings += 1 }
        return listing
    }

    func download(
        _ file: LocalModelFile, of repository: LocalModelRepository, from offset: Int64, appendingTo destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        state.withLock { $0.requests.append((file.path, offset)) }
        var data = contents[file.path]!
        if state.withLock({ $0.corrupted.contains(file.path) }) { data = Data(repeating: 0x21, count: data.count) }
        if offset == 0 { FileManager.default.createFile(atPath: destination.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var onDisk = offset
        for byte in data.dropFirst(Int(offset)) {
            while state.withLock({ $0.holding }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            if let drop = state.withLock({ $0.dropAfter[file.path] }), onDisk - offset >= drop {
                state.withLock { $0.dropAfter[file.path] = nil }
                throw URLError(.networkConnectionLost)
            }
            try handle.write(contentsOf: Data([byte]))
            onDisk += 1
            progress(onDisk)
            await Task.yield()
        }
    }
}

@MainActor
@Suite struct LocalModelManagerTests {
    let repository = LocalModelRepository(modelID: "org/model", revision: "abc123", approximateBytes: 30)
    let files = [
        "config.json": #"{"model_type":"qwen3_5"}"#,
        "tokenizer.json": "tokens tokens tokens",
        "model.safetensors": "weights weights weights weights",
    ]

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("org--model", isDirectory: true)
    }

    private func manager(
        _ downloader: FakeDownloader, folder: URL, freeSpace: Int64 = 1_000_000_000_000
    ) -> LocalModelManager {
        LocalModelManager(
            repository: repository, folder: folder, downloader: downloader, safetyMargin: 0,
            freeSpace: { _ in freeSpace })
    }

    private var totalBytes: Int64 { Int64(files.values.map(\.utf8.count).reduce(0, +)) }

    @Test func downloadReportsProgressInBytesThenIsDownloaded() async throws {
        let folder = temporaryFolder()
        let manager = manager(FakeDownloader(files), folder: folder)
        #expect(manager.state == .notDownloaded)
        #expect(!manager.isModelAvailable)

        var seen: [LocalModelState] = []
        manager.onStateChange = { seen.append($0) }
        await manager.download()

        let progress = seen.compactMap { state -> LocalDownloadProgress? in
            if case .downloading(let progress) = state { return progress }
            return nil
        }
        #expect(progress.contains { $0.totalBytes == totalBytes && $0.receivedBytes > 0 && $0.fraction < 1 })
        #expect(progress.map(\.receivedBytes) == progress.map(\.receivedBytes).sorted())
        #expect(manager.state == .downloaded(bytes: totalBytes))
        #expect(manager.isModelAvailable)
        for (name, text) in files {
            #expect(try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) == text)
        }
    }

    @Test func aDroppedConnectionFailsAndRetryResumesWhereItStopped() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        downloader.state.withLock { $0.dropAfter["model.safetensors"] = 10 }
        let manager = manager(downloader, folder: folder)

        await manager.download()
        guard case .failed(.downloadFailed) = manager.state else {
            Issue.record("expected a failed download, got \(manager.state)")
            return
        }
        #expect(!manager.isModelAvailable)

        await manager.download()
        #expect(manager.state == .downloaded(bytes: totalBytes))
        let weights = downloader.state.withLock { $0.requests.filter { $0.path == "model.safetensors" }.map(\.offset) }
        #expect(weights == [0, 10], "the retry asks only for the bytes still missing")
        #expect(
            try String(contentsOf: folder.appendingPathComponent("model.safetensors"), encoding: .utf8)
                == files["model.safetensors"])
    }

    @Test func aRelaunchedManagerResumesAPartialDownload() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        downloader.state.withLock { $0.dropAfter["tokenizer.json"] = 4 }
        await manager(downloader, folder: folder).download()

        let relaunched = manager(downloader, folder: folder)
        #expect(relaunched.state == .notDownloaded)
        await relaunched.download()

        #expect(relaunched.state == .downloaded(bytes: totalBytes))
        #expect(downloader.state.withLock { $0.requests.last { $0.path == "tokenizer.json" }?.offset } == 4)
    }

    @Test func cancelStopsTheDownloadAndDiscardsIt() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        downloader.state.withLock { $0.holding = true }
        let manager = manager(downloader, folder: folder)

        let download = Task { await manager.download() }
        while downloader.state.withLock({ $0.requests.isEmpty }) { try await Task.sleep(for: .milliseconds(2)) }
        guard case .downloading = manager.state else {
            Issue.record("expected downloading, got \(manager.state)")
            return
        }

        await manager.cancel()
        await download.value

        #expect(manager.state == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func deleteRemovesTheModelAndReportsTheSpaceFreed() async throws {
        let folder = temporaryFolder()
        let manager = manager(FakeDownloader(files), folder: folder)
        await manager.download()

        let freed = await manager.delete()

        #expect(freed >= totalBytes)
        #expect(manager.state == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(self.manager(FakeDownloader(files), folder: folder).state == .notDownloaded)
    }

    @Test func refusesToStartWithoutEnoughFreeSpace() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        let manager = LocalModelManager(
            repository: repository, folder: folder, downloader: downloader, safetyMargin: 100, freeSpace: { _ in 120 })

        await manager.download()

        #expect(manager.state == .failed(.insufficientSpace(needed: totalBytes + 100, available: 120)))
        #expect(downloader.state.withLock { $0.requests.isEmpty }, "no file was fetched")
        if case .failed(let failure) = manager.state { #expect(failure.message.contains("Not enough free storage")) }
    }

    @Test func aFileThatFailsVerificationIsDiscardedAndRetryFetchesItAgain() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        downloader.state.withLock { $0.corrupted = ["model.safetensors"] }
        let manager = manager(downloader, folder: folder)

        await manager.download()

        #expect(manager.state == .failed(.verificationFailed(file: "model.safetensors")))
        #expect(!manager.isModelAvailable)
        #expect(self.manager(downloader, folder: folder).state == .notDownloaded)

        downloader.state.withLock { $0.corrupted = [] }
        await manager.download()
        #expect(manager.state == .downloaded(bytes: totalBytes))
        #expect(downloader.state.withLock { $0.requests.last { $0.path == "model.safetensors" }?.offset } == 0)
    }

    @Test func smallFilesAreVerifiedByTheirGitBlobID() async throws {
        // The git blob id of "hello\n" (6 bytes).
        let blob = LocalModelFile(path: "config.json", size: 6, gitBlobID: "ce013625030ba8dba906f756967f9e9ca394464a")
        let good = OneFileDownloader(file: blob, served: "hello\n")
        let manager = LocalModelManager(
            repository: repository, folder: temporaryFolder(), downloader: good, safetyMargin: 0, freeSpace: { _ in .max })
        await manager.download()
        #expect(manager.state == .downloaded(bytes: 6))

        let bad = OneFileDownloader(file: blob, served: "hellO\n")
        let other = LocalModelManager(
            repository: repository, folder: temporaryFolder(), downloader: bad, safetyMargin: 0, freeSpace: { _ in .max })
        await other.download()
        #expect(other.state == .failed(.verificationFailed(file: "config.json")))
    }

    @Test func downloadedFilesAreExcludedFromBackup() async throws {
        let folder = temporaryFolder()
        let manager = manager(FakeDownloader(files), folder: folder)
        await manager.download()

        #expect(isExcludedFromBackup(folder))
        #expect(isExcludedFromBackup(folder.appendingPathComponent("model.safetensors")))
    }

    /// Whether backup skips the item. Reads the attribute `isExcludedFromBackup` writes, because reading the resource
    /// value back reports `false` under some sandboxes (the agent's test runs) even when it is set.
    private func isExcludedFromBackup(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true { return true }
        return getxattr(url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0
    }

    @Test func aDownloadedModelIsStillDownloadedAfterRelaunch() async throws {
        let folder = temporaryFolder()
        let downloader = FakeDownloader(files)
        await manager(downloader, folder: folder).download()

        let relaunched = manager(downloader, folder: folder)
        #expect(relaunched.state == .downloaded(bytes: totalBytes))
        #expect(relaunched.isModelAvailable)
        await relaunched.download()
        #expect(downloader.state.withLock { $0.listings } == 1, "nothing is fetched again")
    }

    @Test func onlyTheFilesTheModelNeedsAreFetched() async throws {
        let extra = files.merging(["README.md": "readme", "optiq/vision.safetensors": "v"]) { a, _ in a }
        let downloader = FakeDownloader(extra)
        let manager = manager(downloader, folder: temporaryFolder())
        await manager.download()

        #expect(manager.state == .downloaded(bytes: totalBytes))
        #expect(Set(downloader.state.withLock { $0.requests.map(\.path) }) == Set(files.keys))
    }
}

/// Serves one file, whatever its listing says.
struct OneFileDownloader: LocalModelDownloader {
    let file: LocalModelFile
    let served: String

    func files(of repository: LocalModelRepository) async throws -> [LocalModelFile] { [file] }

    func download(
        _ file: LocalModelFile, of repository: LocalModelRepository, from offset: Int64, appendingTo destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try Data(served.utf8).write(to: destination)
        progress(Int64(served.utf8.count))
    }
}
