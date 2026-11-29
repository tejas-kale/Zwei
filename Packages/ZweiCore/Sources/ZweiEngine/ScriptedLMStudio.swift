import Foundation
import Synchronization
import ZweiDomain

/// How a ``ScriptedLMStudio`` answers a reachability probe (`GET /v1/models`).
public enum ScriptedLMStudioProbe: Sendable, Hashable {
    /// Answers HTTP 200 at once.
    case reachable
    /// Refuses the probe with HTTP 503 at once.
    case unreachable
    /// Waits for this long before answering, simulating a sleeping or unreachable Mac.
    case stall(for: Duration)
}

/// One scripted answer from a ``ScriptedLMStudio`` chat completion call.
public enum ScriptedLMStudioReply: Sendable, Hashable {
    /// Streams this text and finishes, reporting these token counts.
    case text(String, tokensIn: Int = 10, tokensOut: Int = 5)
    /// Fails with this HTTP status and message.
    case error(Int = 500, String)
    /// Sends nothing for this long, simulating a Mac that stalls mid-call.
    case stall(for: Duration)
}

/// What one completion request to a ``ScriptedLMStudio`` carried.
public struct LMStudioRequest: Sendable, Hashable {
    public var url: URL
    public var model: String
    public var apiKey: String?
    public var prompt: String
    public var transcript: [ScriptedRequest.Turn]
}

/// A fake LM Studio server for tests and previews, served on the wire through a `URLProtocol`.
///
/// The engine talks to it just as it talks to a real LM Studio server: `GET <baseURL>/models` for reachability
/// probes, and `POST <baseURL>/chat/completions` through PiDurableKit's OpenAI-compatible provider.
public final class ScriptedLMStudio: Sendable {
    let id = UUID().uuidString
    private let state: Mutex<State>

    private struct State {
        var reachability: ScriptedLMStudioProbe
        var availableModels: [String]
        var probeCount = 0
        var queue: [ScriptedLMStudioReply] = []
        var requests: [LMStudioRequest] = []
    }

    public init(reachability: ScriptedLMStudioProbe = .reachable, models: [String] = []) {
        state = Mutex(State(reachability: reachability, availableModels: models))
    }

    public func setReachability(_ probe: ScriptedLMStudioProbe) {
        state.withLock { $0.reachability = probe }
    }

    public func setModels(_ models: [String]) {
        state.withLock { $0.availableModels = models }
    }

    /// Queues replies for the next completion requests.
    public func script(_ replies: ScriptedLMStudioReply...) {
        state.withLock { $0.queue.append(contentsOf: replies) }
    }

    /// How many reachability probes (`GET /v1/models`) this fake received.
    public var probeCount: Int { state.withLock { $0.probeCount } }

    /// Every chat completion request this fake received, in order.
    public var requests: [LMStudioRequest] { state.withLock { $0.requests } }

    /// A network session configuration routed to this fake.
    var sessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedLMStudioProtocol.self]
        ScriptedLMStudioProtocol.register(self)
        var headers = configuration.httpAdditionalHeaders ?? [:]
        headers[ScriptedLMStudioProtocol.header] = id
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    fileprivate func recordProbe() -> (ScriptedLMStudioProbe, [String]) {
        state.withLock { state in
            state.probeCount += 1
            return (state.reachability, state.availableModels)
        }
    }

    fileprivate func answer(_ request: LMStudioRequest) -> ScriptedLMStudioReply? {
        state.withLock { state in
            state.requests.append(request)
            return state.queue.isEmpty ? nil : state.queue.removeFirst()
        }
    }
}

final class ScriptedLMStudioProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Zwei-Scripted-LMStudio"
    private static let fakes = Mutex<[String: WeakFake]>([:])
    private let loadingTask = Mutex<Task<Void, Never>?>(nil)

    private struct WeakFake: @unchecked Sendable {
        weak var fake: ScriptedLMStudio?
    }

    static func register(_ fake: ScriptedLMStudio) {
        fakes.withLock { $0[fake.id] = WeakFake(fake: fake) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host != OpenRouter.baseURL.host && request.value(forHTTPHeaderField: Self.header) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        let fake = Self.fakes.withLock { $0[id]?.fake }
        guard let url = request.url else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        struct Box: @unchecked Sendable { let owner: ScriptedLMStudioProtocol }
        let box = Box(owner: self)

        if request.httpMethod?.uppercased() == "GET", url.path.hasSuffix("/models") {
            let (behaviour, models) = fake?.recordProbe() ?? (.unreachable, [])
            let loading = Task {
                switch behaviour {
                case .reachable:
                    let http = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["content-type": "application/json"])!
                    let payload: [String: Any] = [
                        "object": "list",
                        "data": models.map { ["id": $0, "object": "model"] },
                    ]
                    let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"data\":[]}".utf8)
                    box.owner.client?.urlProtocol(box.owner, didReceive: http, cacheStoragePolicy: .notAllowed)
                    box.owner.client?.urlProtocol(box.owner, didLoad: body)
                    box.owner.client?.urlProtocolDidFinishLoading(box.owner)
                case .unreachable:
                    let http = HTTPURLResponse(
                        url: url, statusCode: 503, httpVersion: "HTTP/1.1",
                        headerFields: ["content-type": "application/json"])!
                    box.owner.client?.urlProtocol(box.owner, didReceive: http, cacheStoragePolicy: .notAllowed)
                    box.owner.client?.urlProtocolDidFinishLoading(box.owner)
                case .stall(let duration):
                    try? await Task.sleep(for: duration)
                    guard !Task.isCancelled else { return }
                    let http = HTTPURLResponse(
                        url: url, statusCode: 503, httpVersion: "HTTP/1.1",
                        headerFields: ["content-type": "application/json"])!
                    box.owner.client?.urlProtocol(box.owner, didReceive: http, cacheStoragePolicy: .notAllowed)
                    box.owner.client?.urlProtocolDidFinishLoading(box.owner)
                }
            }
            loadingTask.withLock { $0 = loading }
            return
        }

        let body = Self.json(Self.body(of: request))
        let messages = body["messages"] as? [[String: Any]] ?? []
        let prompt = messages.last { $0["role"] as? String == "user" }.map(Self.text(of:)) ?? ""
        let recorded = LMStudioRequest(
            url: url,
            model: body["model"] as? String ?? "",
            apiKey: request.value(forHTTPHeaderField: "Authorization").map { String($0.trimmingPrefix("Bearer ")) },
            prompt: prompt,
            transcript: messages.compactMap { message in
                guard let role = (message["role"] as? String).flatMap(Role.init(rawValue:)) else { return nil }
                return ScriptedRequest.Turn(role: role, text: Self.text(of: message))
            })
        let reply = fake?.answer(recorded)
        let loading = Task {
            if case .stall(let duration)? = reply {
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                let (status, chunks) = Self.error(504, "LM Studio timed out")
                Self.send(status: status, chunks: chunks, url: url, protocol: box.owner, client: box.owner.client)
                return
            }
            let (status, chunks) = Self.response(to: reply, model: recorded.model)
            let contentType = status == 200 ? "text/event-stream" : "application/json"
            let http = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["content-type": contentType])!
            box.owner.client?.urlProtocol(box.owner, didReceive: http, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                try? await Task.sleep(for: .milliseconds(5))
                guard !Task.isCancelled else { return }
                box.owner.client?.urlProtocol(box.owner, didLoad: Data(chunk.utf8))
            }
            box.owner.client?.urlProtocolDidFinishLoading(box.owner)
        }
        loadingTask.withLock { $0 = loading }
    }

    override func stopLoading() {
        loadingTask.withLock { $0?.cancel() }
    }

    // MARK: Wire format

    private static func send(
        status: Int, chunks: [String], url: URL, protocol urlProtocol: URLProtocol, client: (any URLProtocolClient)?
    ) {
        let http = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(urlProtocol, didReceive: http, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(urlProtocol, didLoad: Data(chunk.utf8)) }
        client?.urlProtocolDidFinishLoading(urlProtocol)
    }

    private static func response(to reply: ScriptedLMStudioReply?, model: String) -> (Int, [String]) {
        switch reply {
        case .text(let text, let tokensIn, let tokensOut):
            func chunk(_ delta: String, finish: Bool = false) -> String {
                let event: [String: Any] = [
                    "id": "lm-1", "object": "chat.completion.chunk", "created": 1, "model": model,
                    "choices": [["index": 0, "delta": ["content": delta], "finish_reason": finish ? "stop" : NSNull()]],
                ]
                return sse(event)
            }
            var words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            words = words.enumerated().map { $0.offset == 0 ? $0.element : " " + $0.element }
            var chunks = words.dropLast().map { chunk($0) }
            chunks.append(chunk(words.last ?? "", finish: true))
            chunks.append(
                sse([
                    "id": "lm-1", "object": "chat.completion.chunk", "created": 1, "model": model, "choices": [],
                    "usage": [
                        "prompt_tokens": tokensIn, "completion_tokens": tokensOut, "total_tokens": tokensIn + tokensOut,
                    ],
                ]))
            chunks.append("data: [DONE]\n\n")
            return (200, chunks)
        case .error(let status, let message):
            return error(status, message)
        case .stall:
            return error(504, "LM Studio timed out")
        case nil:
            return error(500, "No scripted reply")
        }
    }

    private static func error(_ status: Int, _ message: String) -> (Int, [String]) {
        let body: [String: Any] = ["error": ["code": status, "message": message]]
        return (status, [String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)])
    }

    private static func sse(_ event: [String: Any]) -> String {
        "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\n"
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        var data = Data()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func text(of message: [String: Any]) -> String {
        if let text = message["content"] as? String { return text }
        let parts = message["content"] as? [[String: Any]] ?? []
        return parts.compactMap { $0["text"] as? String }.joined()
    }
}
