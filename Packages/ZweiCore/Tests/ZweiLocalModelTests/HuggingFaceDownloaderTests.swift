import Foundation
import Synchronization
import Testing
import ZweiLocalModel

/// Answers requests from a table instead of the network, recording each request.
final class StubHuggingFace: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data
    }

    nonisolated(unsafe) static var respond: @Sendable (URLRequest) -> Response = { _ in Response(status: 404, body: Data()) }
    static let requests = Mutex<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        let answer = Self.respond(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct HuggingFaceDownloaderTests {
    let repository = LocalModelRepository(modelID: "org/model", revision: "abc123", approximateBytes: 10)

    private func downloader() -> HuggingFaceDownloader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubHuggingFace.self]
        StubHuggingFace.requests.withLock { $0 = [] }
        return HuggingFaceDownloader(configuration: configuration)
    }

    private func temporaryFile(_ contents: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        if let contents { try Data(contents.utf8).write(to: url) }
        return url
    }

    @Test func listsTheRepositoryAtItsPinnedRevisionWithPublishedSizesAndHashes() async throws {
        let downloader = downloader()
        StubHuggingFace.respond = { _ in
            .init(status: 200, body: Data("""
                [{"type":"directory","oid":"d1","size":0,"path":"optiq"},
                 {"type":"file","oid":"b1","size":3366,"path":"config.json"},
                 {"type":"file","oid":"b2","size":3034300695,"path":"model.safetensors",
                  "lfs":{"oid":"5fb9acd0","size":3034300695,"pointerSize":135}}]
                """.utf8))
        }

        let files = try await downloader.files(of: repository)

        #expect(files == [
            LocalModelFile(path: "config.json", size: 3366, gitBlobID: "b1"),
            LocalModelFile(path: "model.safetensors", size: 3_034_300_695, sha256: "5fb9acd0"),
        ])
        let url = try #require(StubHuggingFace.requests.withLock { $0.first?.url })
        #expect(url.absoluteString == "https://huggingface.co/api/models/org/model/tree/abc123?recursive=true")
    }

    @Test func downloadsAFileFromItsPinnedRevision() async throws {
        let downloader = downloader()
        StubHuggingFace.respond = { _ in .init(status: 200, body: Data("hello world".utf8)) }
        let destination = try temporaryFile(nil)
        let reported = Mutex<Int64>(0)

        try await downloader.download(
            LocalModelFile(path: "config.json", size: 11), of: repository, from: 0, appendingTo: destination,
            progress: { bytes in reported.withLock { $0 = bytes } })

        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello world")
        #expect(reported.withLock { $0 } == 11)
        let request = try #require(StubHuggingFace.requests.withLock { $0.first })
        #expect(request.url?.absoluteString == "https://huggingface.co/org/model/resolve/abc123/config.json")
        #expect(request.value(forHTTPHeaderField: "Range") == nil)
    }

    @Test func resumesWithARangeRequestAndAppends() async throws {
        let downloader = downloader()
        StubHuggingFace.respond = { _ in
            .init(status: 206, headers: ["Content-Range": "bytes 6-10/11"], body: Data("world".utf8))
        }
        let destination = try temporaryFile("hello ")

        try await downloader.download(
            LocalModelFile(path: "config.json", size: 11), of: repository, from: 6, appendingTo: destination,
            progress: { _ in })

        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello world")
        #expect(StubHuggingFace.requests.withLock { $0.first?.value(forHTTPHeaderField: "Range") } == "bytes=6-")
    }

    @Test func startsOverWhenTheServerIgnoresTheRange() async throws {
        let downloader = downloader()
        StubHuggingFace.respond = { _ in .init(status: 200, body: Data("hello world".utf8)) }
        let destination = try temporaryFile("hello ")

        try await downloader.download(
            LocalModelFile(path: "config.json", size: 11), of: repository, from: 6, appendingTo: destination,
            progress: { _ in })

        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello world")
    }

    @Test func aServerErrorFailsTheDownload() async throws {
        let downloader = downloader()
        StubHuggingFace.respond = { _ in .init(status: 404, body: Data("Entry not found".utf8)) }
        let destination = try temporaryFile(nil)

        await #expect(throws: HuggingFaceDownloader.Failure.self) {
            try await downloader.download(
                LocalModelFile(path: "config.json", size: 11), of: repository, from: 0, appendingTo: destination,
                progress: { _ in })
        }
    }
}
