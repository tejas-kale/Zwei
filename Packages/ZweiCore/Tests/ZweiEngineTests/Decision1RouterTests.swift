import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

@Suite(.serialized) struct Decision1RouterTests {
    private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
        static let handler = Mutex<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler.withLock({ $0 }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: 4096)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    @Test func postsChoiceQuestionWithRecentEntriesAndParsesBrain() async throws {
        let captured = Mutex<(URL?, String?, String?, Data?)>((nil, nil, nil, nil))
        MockURLProtocol.handler.withLock {
            $0 = { request in
                captured.withLock {
                    $0 = (
                        request.url,
                        request.httpMethod,
                        request.value(forHTTPHeaderField: "x-goog-api-key"),
                        Self.bodyData(of: request)
                    )
                }
                let json = """
                {
                  "answers": {
                    "brain": {
                      "choice": "gemini-4-neon",
                      "confidence": 0.91
                    }
                  },
                  "usage": { "total_output_tokens": 0 }
                }
                """
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
        }
        defer { MockURLProtocol.handler.withLock { $0 = nil } }

        let base = URL(string: "https://example.test/v1beta")!
        let router = Decision1Router(apiKey: "secret-key", baseURL: base, session: makeSession())
        let device = DeviceID("mac")
        // Pass 10 recent entries; only the last 8 should be included in the input.
        let recent = (1...10).map { i in
            SourceEntry(
                kind: i.isMultiple(of: 2) ? .reply : .message,
                writtenAt: Date(timeIntervalSince1970: Double(i)),
                device: device,
                text: "entry-\(i)")
        }

        let brain = try await router.route(message: "Design a distributed consensus protocol", recentEntries: recent)
        #expect(brain == .neon)

        let (url, method, apiKey, bodyData) = captured.withLock { $0 }
        #expect(url?.absoluteString == "https://example.test/v1beta/decisions")
        #expect(method == "POST")
        #expect(apiKey == "secret-key")

        let rawBody = try #require(bodyData)
        let json = try #require(try JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
        #expect(json["model"] as? String == "gemini-decision-1")
        let input = try #require(json["input"] as? String)
        #expect(input.contains("Design a distributed consensus protocol"))
        #expect(!input.contains("entry-1\n"))
        #expect(!input.contains("entry-2\n"))
        #expect(input.contains("entry-3"))
        #expect(input.contains("entry-10"))
        #expect(!input.contains("Core"))

        let questions = try #require(json["questions"] as? [String: Any])
        let brainQuestion = try #require(questions["brain"] as? [String: Any])
        #expect(brainQuestion["type"] as? String == "choice")
        let criteria = try #require(brainQuestion["criteria"] as? [String: String])
        #expect(Set(criteria.keys) == Set(Brain.geminiBrains.map(\.modelID)))
        #expect(criteria[Brain.private.modelID] == nil)
    }

    @Test func excludesPrivateFromChoicesAndRejectsPrivateResponse() async throws {
        let captured = Mutex<Data?>(nil)
        MockURLProtocol.handler.withLock {
            $0 = { request in
                captured.withLock { $0 = Self.bodyData(of: request) }
                let json = #"{"answers":{"brain":{"choice":"\#(Brain.private.modelID)"}}}"#
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
        }
        defer { MockURLProtocol.handler.withLock { $0 = nil } }

        let router = Decision1Router(
            apiKey: "secret-key",
            baseURL: URL(string: "https://example.test/v1beta")!,
            session: makeSession(),
            availableBrains: Brain.allCases
        )
        await #expect(throws: Decision1Error.unknownChoice(Brain.private.modelID)) {
            _ = try await router.route(message: "Hi", recentEntries: [])
        }

        let rawBody = try #require(captured.withLock { $0 })
        let json = try #require(try JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
        let questions = try #require(json["questions"] as? [String: Any])
        let brainQuestion = try #require(questions["brain"] as? [String: Any])
        let criteria = try #require(brainQuestion["criteria"] as? [String: String])
        #expect(Set(criteria.keys) == Set(Brain.geminiBrains.map(\.modelID)))
        #expect(criteria[Brain.private.modelID] == nil)
    }

    @Test func throwsOnHTTPErrorOrUnknownChoice() async throws {
        MockURLProtocol.handler.withLock {
            $0 = { request in
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (response, Data("Internal error".utf8))
            }
        }
        defer { MockURLProtocol.handler.withLock { $0 = nil } }

        let router = Decision1Router(
            apiKey: "secret-key", baseURL: URL(string: "https://example.test/v1beta")!, session: makeSession())
        await #expect(throws: Decision1Error.httpError(statusCode: 500, body: "Internal error")) {
            _ = try await router.route(message: "Hi", recentEntries: [])
        }

        MockURLProtocol.handler.withLock {
            $0 = { request in
                let json = #"{"answers":{"brain":{"choice":"gemini-unknown"}}}"#
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
        }
        await #expect(throws: Decision1Error.unknownChoice("gemini-unknown")) {
            _ = try await router.route(message: "Hi", recentEntries: [])
        }
    }
}
