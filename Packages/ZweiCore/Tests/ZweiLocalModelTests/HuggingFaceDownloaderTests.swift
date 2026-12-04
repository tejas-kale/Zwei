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
        if let location = answer.headers["Location"], let url = URL(string: location) {
            var redirect = request
            redirect.url = url
            redirect.setValue(nil, forHTTPHeaderField: "Range")
            client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct HuggingFaceDownloaderTests {
    let repository = LocalModelRepository(modelID: "org/model", revision: "abc123", approximateBytes: 10)

    private func downloader(token: @escaping @Sendable () async throws -> String? = { nil }) -> HuggingFaceDownloader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubHuggingFace.self]
        StubHuggingFace.requests.withLock { $0 = [] }
        return HuggingFaceDownloader(configuration: configuration, token: token)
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
        #expect(StubHuggingFace.requests.withLock { $0.first?.value(forHTTPHeaderField: "Authorization") } == nil)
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

    @MainActor
    @Test(arguments: [6, 11]) func resumesAStagedFile(bytesReceived: Int) async throws {
        let downloader = downloader()
        let folder = try temporaryFile(nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = LocalModelManager(
            repository: repository, folder: folder, downloader: downloader, safetyMargin: 0,
            freeSpace: { _ in .max }, requiresWiFi: false)
        let contents = Data("hello world".utf8)
        // A transfer can end before verification even if every byte made it to disk.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try contents.prefix(bytesReceived).write(to: folder.appendingPathComponent("model.safetensors.partial"))
        StubHuggingFace.respond = { request in
            if request.url?.path.hasPrefix("/api/") == true {
                return .init(status: 200, body: Data("""
                    [{"type":"file","oid":"b1","size":11,"path":"model.safetensors",
                      "lfs":{"oid":"b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"}}]
                    """.utf8))
            }
            switch request.value(forHTTPHeaderField: "Range") {
            case "bytes=6-":
                return .init(status: 206, headers: ["Content-Range": "bytes 6-10/11"], body: contents.suffix(5))
            default:
                return .init(status: 416, headers: ["Content-Range": "bytes */11"], body: Data())
            }
        }

        await manager.download()

        #expect(manager.state == .downloaded(bytes: 11))
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == contents)
        let ranges = StubHuggingFace.requests.withLock { $0.compactMap { $0.value(forHTTPHeaderField: "Range") } }
        #expect(ranges == (bytesReceived == contents.count ? [] : ["bytes=6-"]))
    }

    @Test func readsTheCurrentTokenForListingsAndResumedTransfers() async throws {
        let token = Mutex<String?>("listing-token")
        let downloader = downloader(token: { token.withLock { $0 } })
        StubHuggingFace.respond = { request in
            if request.url?.path.hasPrefix("/api/") == true {
                return .init(status: 200, body: Data("[]".utf8))
            }
            return .init(status: 206, headers: ["Content-Range": "bytes 6-10/11"], body: Data("world".utf8))
        }
        _ = try await downloader.files(of: repository)
        token.withLock { $0 = "replacement-token" }
        let destination = try temporaryFile("hello ")
        defer { try? FileManager.default.removeItem(at: destination) }

        try await downloader.download(
            LocalModelFile(path: "model.safetensors", size: 11), of: repository, from: 6, appendingTo: destination,
            progress: { _ in })

        let requests = StubHuggingFace.requests.withLock { $0 }
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == [
            "Bearer listing-token", "Bearer replacement-token",
        ])
        #expect(requests.last?.value(forHTTPHeaderField: "Range") == "bytes=6-")
        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello world")
    }

    @Test func sendsTheRangeButKeepsTheTokenOffTheCDN() async throws {
        let downloader = downloader(token: { "hub-token" })
        StubHuggingFace.respond = { request in
            if request.url?.host == "huggingface.co" {
                return .init(status: 302, headers: ["Location": "https://cdn.example/weights"], body: Data())
            }
            return .init(status: 206, headers: ["Content-Range": "bytes 6-10/11"], body: Data("world".utf8))
        }
        let destination = try temporaryFile("hello ")
        defer { try? FileManager.default.removeItem(at: destination) }

        try await downloader.download(
            LocalModelFile(path: "model.safetensors", size: 11), of: repository, from: 6, appendingTo: destination,
            progress: { _ in })

        let requests = StubHuggingFace.requests.withLock { $0 }
        #expect(requests.map { $0.url?.host } == ["huggingface.co", "cdn.example"])
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer hub-token", nil])
        #expect(requests.last?.value(forHTTPHeaderField: "Range") == "bytes=6-")
        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello world")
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
