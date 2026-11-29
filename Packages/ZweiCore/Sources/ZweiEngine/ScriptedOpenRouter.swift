import Foundation
import Synchronization
import ZweiDomain

/// One scripted answer from a ``ScriptedOpenRouter``.
public enum ScriptedOpenRouterReply: Sendable, Hashable {
    /// Streams this text and finishes, reporting these token counts.
    case text(String, tokensIn: Int = 10, tokensOut: Int = 5)
    /// HTTP 429, as OpenRouter answers when a model is rate limited.
    case rateLimited
    /// HTTP 402, as OpenRouter answers when the account or key has no credits left.
    case outOfCredits
    /// HTTP 403, as OpenRouter answers when a key's budget limit is reached.
    case budgetLimitReached
    /// Streams a call of this tool with these string arguments (`finish_reason: tool_calls`).
    case toolCall(String, [String: String])
}

/// A fake OpenRouter for tests and previews, served on the wire.
///
/// The engine talks to it exactly as it talks to OpenRouter: the kit's OpenAI-compatible provider sends real HTTP
/// requests to `https://openrouter.ai/api/v1`, and this fake answers them through a `URLProtocol` on the engine's own
/// network session. So tests can check what OpenRouter would have been sent: the model, the API key and the
/// zero-retention routing fields.
///
/// Replies are used in order, one per request. With none left, a request fails with HTTP 500.
public final class ScriptedOpenRouter: Sendable {
    let id = UUID().uuidString
    private let state = Mutex(State())

    private struct State {
        var queue: [ScriptedOpenRouterReply] = []
        var requests: [OpenRouterRequest] = []
    }

    public init() {}

    /// Queues replies for the next requests.
    public func script(_ replies: ScriptedOpenRouterReply...) {
        state.withLock { $0.queue.append(contentsOf: replies) }
    }

    /// Every request this fake received, in order.
    public var requests: [OpenRouterRequest] { state.withLock { $0.requests } }

    /// The network session the engine must use to reach this fake.
    var sessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedOpenRouterProtocol.self]
        ScriptedOpenRouterProtocol.register(self)
        // Requests carry the fake's id so concurrent tests each reach their own fake.
        var headers = configuration.httpAdditionalHeaders ?? [:]
        headers[ScriptedOpenRouterProtocol.header] = id
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    fileprivate func answer(_ request: OpenRouterRequest) -> ScriptedOpenRouterReply? {
        state.withLock { state in
            state.requests.append(request)
            return state.queue.isEmpty ? nil : state.queue.removeFirst()
        }
    }
}

/// What one request to a ``ScriptedOpenRouter`` carried. No other request fields matter to Zwei's tests.
public struct OpenRouterRequest: Sendable, Hashable {
    /// The OpenRouter model id, for example `anthropic/claude-sonnet-4.5`.
    public var model: String
    /// The request's `provider.zdr`: whether OpenRouter may route it only to zero-data-retention endpoints.
    public var requiresZeroRetention: Bool
    /// The request's `provider.data_collection` (`deny` or `allow`), if set.
    public var dataCollection: String?
    /// The bearer token the request was sent with.
    public var apiKey: String?
    /// The last user message's text.
    public var prompt: String
    /// The user and assistant messages the request carried, in order.
    public var transcript: [ScriptedRequest.Turn]
    /// Any tool result messages (`role == "tool"`) the request carried, in order.
    public var toolResults: [String]
}

final class ScriptedOpenRouterProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Zwei-Scripted-OpenRouter"
    private static let fakes = Mutex<[String: WeakFake]>([:])

    private struct WeakFake: @unchecked Sendable {
        weak var fake: ScriptedOpenRouter?
    }

    static func register(_ fake: ScriptedOpenRouter) {
        fakes.withLock { $0[fake.id] = WeakFake(fake: fake) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == OpenRouter.baseURL.host
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        let fake = Self.fakes.withLock { $0[id]?.fake }
        let body = Self.json(Self.body(of: request))
        let provider = body["provider"] as? [String: Any]
        let messages = body["messages"] as? [[String: Any]] ?? []
        let prompt = messages.last { $0["role"] as? String == "user" }.map(Self.text(of:)) ?? ""
        let recorded = OpenRouterRequest(
            model: body["model"] as? String ?? "",
            requiresZeroRetention: provider?["zdr"] as? Bool ?? false,
            dataCollection: provider?["data_collection"] as? String,
            apiKey: request.value(forHTTPHeaderField: "Authorization").map { String($0.trimmingPrefix("Bearer ")) },
            prompt: prompt,
            transcript: messages.compactMap { message in
                guard let role = (message["role"] as? String).flatMap(Role.init(rawValue:)) else { return nil }
                return ScriptedRequest.Turn(role: role, text: Self.text(of: message))
            },
            toolResults: messages.compactMap { message in
                guard (message["role"] as? String) == "tool" else { return nil }
                return Self.text(of: message)
            })
        let (status, chunks) = Self.response(to: fake?.answer(recorded), model: recorded.model)
        let contentType = status == 200 ? "text/event-stream" : "application/json"
        let http = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["content-type": contentType])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        struct Box: @unchecked Sendable { let owner: ScriptedOpenRouterProtocol }
        let box = Box(owner: self)
        Task {
            for chunk in chunks {
                try? await Task.sleep(for: .milliseconds(5))
                box.owner.client?.urlProtocol(box.owner, didLoad: Data(chunk.utf8))
            }
            box.owner.client?.urlProtocolDidFinishLoading(box.owner)
        }
    }

    override func stopLoading() {}

    // MARK: Wire format

    private static func response(to reply: ScriptedOpenRouterReply?, model: String) -> (Int, [String]) {
        switch reply {
        case .text(let text, let tokensIn, let tokensOut):
            func chunk(_ delta: String, finish: Bool = false) -> String {
                let event: [String: Any] = [
                    "id": "gen-1", "object": "chat.completion.chunk", "created": 1, "model": model,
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
                    "id": "gen-1", "object": "chat.completion.chunk", "created": 1, "model": model, "choices": [],
                    "usage": [
                        "prompt_tokens": tokensIn, "completion_tokens": tokensOut, "total_tokens": tokensIn + tokensOut,
                    ],
                ]))
            chunks.append("data: [DONE]\n\n")
            return (200, chunks)
        case .toolCall(let name, let arguments):
            let encoded = String(decoding: try! JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
            let call: [String: Any] = [
                "index": 0, "id": "call_1", "type": "function", "function": ["name": name, "arguments": encoded],
            ]
            return (
                200,
                [
                    sse([
                        "id": "gen-1", "object": "chat.completion.chunk", "created": 1, "model": model,
                        "choices": [["index": 0, "delta": ["tool_calls": [call]], "finish_reason": "tool_calls"]],
                    ]),
                    "data: [DONE]\n\n",
                ])
        case .rateLimited:
            return error(429, "Rate limit exceeded: \(model) is temporarily rate-limited upstream")
        case .outOfCredits:
            return error(402, "Insufficient credits. Add more using https://openrouter.ai/credits")
        case .budgetLimitReached:
            return error(403, "Key limit exceeded (weekly limit). Manage it at https://openrouter.ai/settings/keys")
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
