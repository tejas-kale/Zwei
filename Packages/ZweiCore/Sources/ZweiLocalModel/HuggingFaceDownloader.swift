import Foundation
import ZweiDomain

/// Fetches a model from Hugging Face over HTTPS: the file listing from the Hub API, each file from `resolve/<revision>`,
/// resuming with a `Range` request. Public repositories can also be fetched anonymously.
public struct HuggingFaceDownloader: LocalModelDownloader {
    /// A response Hugging Face shouldn't have sent.
    public enum Failure: Error, Sendable, CustomStringConvertible {
        case httpStatus(Int, String)
        case unreadableListing

        public var description: String {
            switch self {
            case .httpStatus(401, _), .httpStatus(403, _):
                "Hugging Face denied access. Check the access token in Local model settings."
            case .httpStatus(let status, let path): "Hugging Face answered \(status) for \(path)."
            case .unreadableListing: "Hugging Face's file listing couldn't be read."
            }
        }
    }

    private let configuration: URLSessionConfiguration
    private let token: @Sendable () async throws -> String?
    private let host = URL(string: "https://huggingface.co")!

    /// - Parameter configuration: The session's configuration; restrict the network here (the iPhone's Wi-Fi only).
    public init(
        configuration: URLSessionConfiguration = .default,
        token: @escaping @Sendable () async throws -> String? = { nil }
    ) {
        self.configuration = configuration
        self.token = token
    }

    /// This device's downloader: Wi-Fi only on the iPhone, any network on the Mac.
    public static var standard: HuggingFaceDownloader {
        standard(token: { nil })
    }

    public static func standard(token: @escaping @Sendable () async throws -> String?) -> HuggingFaceDownloader {
        HuggingFaceDownloader(
            configuration: configuration(wifiOnly: PrivateModelProfile.thisDevice.downloadsOnlyOnWiFi), token: token)
    }

    /// A session configuration that, when `wifiOnly`, never uses mobile data (a personal hotspot included) or a Low
    /// Data network, so a dropped Wi-Fi connection stops the download instead of moving it to cellular.
    public static func configuration(wifiOnly: Bool) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        if wifiOnly {
            configuration.allowsCellularAccess = false
            configuration.allowsExpensiveNetworkAccess = false
            configuration.allowsConstrainedNetworkAccess = false
        }
        return configuration
    }

    public func files(of repository: LocalModelRepository) async throws -> [LocalModelFile] {
        var components = URLComponents(
            url: host.appendingPathComponent("api/models/\(repository.modelID)/tree/\(repository.revision)"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        let request = try await request(to: components.url!)
        let session = URLSession(configuration: configuration, delegate: HuggingFaceRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.httpStatus(status, "the file listing") }
        guard let entries = try? JSONDecoder().decode([TreeEntry].self, from: data) else {
            throw Failure.unreadableListing
        }
        return entries.filter { $0.type == "file" }.map { entry in
            if let lfs = entry.lfs { return LocalModelFile(path: entry.path, size: entry.size, sha256: lfs.oid) }
            return LocalModelFile(path: entry.path, size: entry.size, gitBlobID: entry.oid)
        }
    }

    public func download(
        _ file: LocalModelFile, of repository: LocalModelRepository, from offset: Int64, appendingTo destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        // Always ask the Hub, never a remembered CDN link: its signed redirects expire.
        var request = try await request(
            to: host.appendingPathComponent("\(repository.modelID)/resolve/\(repository.revision)/\(file.path)"))
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

        if !FileManager.default.fileExists(atPath: destination.path) || offset == 0 {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let writer = try StreamingWriter(
            destination: destination, offset: offset, path: file.path, progress: progress)
        let session = URLSession(configuration: configuration, delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await writer.run(task)
        } onCancel: {
            task.cancel()
        }
    }

    private func request(to url: URL) async throws -> URLRequest {
        var request = URLRequest(url: url)
        if let token = try await token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private struct TreeEntry: Decodable {
        struct LFS: Decodable { var oid: String }
        var type: String
        var oid: String
        var size: Int64
        var path: String
        var lfs: LFS?
    }
}

private class HuggingFaceRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        var request = request
        guard let url = request.url, url.scheme == "https" else {
            completionHandler(nil)
            return
        }
        // Signed CDN URLs authorize the transfer themselves. Keep the token on the Hub.
        if url.host != "huggingface.co" || (url.port ?? 443) != 443 {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        completionHandler(request)
    }
}

/// Streams one response body to a file as it arrives, appending to a partial file on `206` and starting over on `200`.
private final class StreamingWriter: HuggingFaceRedirects, URLSessionDataDelegate, @unchecked Sendable {
    // Touched only from the session's serial delegate queue, after `run` has set the continuation.
    private let handle: FileHandle
    private let path: String
    private let progress: @Sendable (Int64) -> Void
    private var onDisk: Int64
    private var lastReported: Int64 = 0
    private var failure: (any Error)?
    private let continuation = Continuation()

    /// Report about every 4 MB, so a 5 GB file doesn't flood the main actor.
    private static let reportEvery: Int64 = 4 << 20

    init(destination: URL, offset: Int64, path: String, progress: @escaping @Sendable (Int64) -> Void) throws {
        handle = try FileHandle(forWritingTo: destination)
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seekToEnd()
        onDisk = offset
        self.path = path
        self.progress = progress
    }

    func run(_ task: URLSessionDataTask) async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation.set(continuation)
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            switch status {
            case 206:
                break
            case 200:
                // The server sent the whole file: start over.
                try handle.truncate(atOffset: 0)
                onDisk = 0
                progress(0)
            default:
                throw HuggingFaceDownloader.Failure.httpStatus(status, path)
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try handle.write(contentsOf: data)
            onDisk += Int64(data.count)
            if onDisk - lastReported >= Self.reportEvery {
                lastReported = onDisk
                progress(onDisk)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        try? handle.synchronize()
        try? handle.close()
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            let cancelled = (error as? URLError)?.code == .cancelled
            continuation.resume(throwing: cancelled ? CancellationError() : error)
        } else {
            progress(onDisk)
            continuation.resume(throwing: nil)
        }
    }
}

/// A continuation resumed exactly once.
private final class Continuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    func set(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(throwing error: (any Error)?) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
