import Foundation
import ZweiDomain

/// The Hugging Face repository this device's Private model comes from, pinned to one commit so a repository update
/// mid-download can't mix files from two versions.
public struct LocalModelRepository: Sendable, Hashable, Codable {
    /// The repository id, which is also the Private Brain's model id (for example `mlx-community/Qwen3.5-4B-MLX-4bit`).
    public var modelID: String
    /// The commit every file is fetched from.
    public var revision: String
    /// The download size Hugging Face publishes, shown before the listing is fetched.
    public var approximateBytes: Int64

    public init(modelID: String, revision: String, approximateBytes: Int64) {
        self.modelID = modelID
        self.revision = revision
        self.approximateBytes = approximateBytes
    }

    /// The Mac's model: Qwen3.5-35B-A3B, mixed 4/8-bit.
    public static let macOS = LocalModelRepository(
        modelID: Brain.macOSPrivateModelID,
        revision: "64e073bdd6d8805271789b44f14e0c8a35086c1b",
        approximateBytes: 22_166_000_000)

    /// The iPhone's model: Qwen3.5-4B, 4-bit.
    public static let iOS = LocalModelRepository(
        modelID: Brain.iOSPrivateModelID,
        revision: "32f3e8ecf65426fc3306969496342d504bfa13f3",
        approximateBytes: 3_061_000_000)

    /// This device's Private model repository.
    public static var `private`: LocalModelRepository {
        #if os(macOS)
            macOS
        #else
            iOS
        #endif
    }

    /// Whether a file of the repository is needed to run the model. Only top-level files are fetched (the loader reads
    /// the weights folder flat, so extras in subfolders such as a vision tower are never used), and not the repository's
    /// README or `.gitattributes`.
    public func needs(_ path: String) -> Bool {
        !path.contains("/") && !path.hasPrefix(".") && path != "README.md"
    }
}

/// One file of a ``LocalModelRepository``, as Hugging Face publishes it.
public struct LocalModelFile: Sendable, Hashable, Codable {
    /// The path within the repository.
    public var path: String
    /// The size in bytes.
    public var size: Int64
    /// The SHA-256 of the contents, for files stored in LFS (the weights and the tokenizer).
    public var sha256: String?
    /// The git blob id (SHA-1 of `"blob <size>\0" + contents`), for small files kept in git itself.
    public var gitBlobID: String?

    public init(path: String, size: Int64, sha256: String? = nil, gitBlobID: String? = nil) {
        self.path = path
        self.size = size
        self.sha256 = sha256
        self.gitBlobID = gitBlobID
    }
}

/// Fetches a ``LocalModelRepository``'s files. The real one talks to Hugging Face over HTTPS
/// (``HuggingFaceDownloader``); tests use a fake.
public protocol LocalModelDownloader: Sendable {
    /// The repository's files at its pinned revision, with their published sizes and hashes.
    func files(of repository: LocalModelRepository) async throws -> [LocalModelFile]

    /// Fetches `file` from byte `offset` onwards and appends it to `destination` (which holds exactly `offset` bytes
    /// already; it is created when `offset` is zero). Reports the bytes of the file on disk as they arrive. When the
    /// server cannot resume, it may start over: truncate `destination` and report from zero.
    ///
    /// Must stop promptly, throwing `CancellationError`, when the calling task is cancelled.
    func download(
        _ file: LocalModelFile, of repository: LocalModelRepository, from offset: Int64, appendingTo destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws
}
