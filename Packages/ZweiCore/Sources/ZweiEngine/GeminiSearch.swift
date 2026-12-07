import Foundation
import ZweiDomain

/// A standalone Gemini request. Grounded results stay with the view that requested them.
public enum GeminiSearch {
    public struct Answer: Sendable {
        public let text: String
        public let sources: [Source]
        public let suggestionsHTML: String?
    }

    public struct Source: Hashable, Sendable {
        public let url: URL
        public let title: String
    }

    public enum Failure: LocalizedError {
        case missingKey
        case unavailableModel
        case rejected(Int?)
        case noAnswer

        public var errorDescription: String? {
            switch self {
            case .missingKey: "Add your Gemini API key in Settings to search."
            case .unavailableModel: "Choose a Gemini model to search the web."
            case .rejected(429): "Gemini’s search quota is unavailable. Check your API project’s billing and limits."
            case .rejected(401), .rejected(403): "Gemini denied the search request. Check your API key and project billing."
            case .rejected(let status?): "Gemini couldn’t complete the search (HTTP \(status))."
            case .rejected(nil): "Gemini returned an invalid response."
            case .noAnswer: "Gemini returned no answer. Try rephrasing your question."
            }
        }
    }

    public static let toolName = "google_search"

    /// System-prompt guidance included when the Google Search tool is registered.
    public static let guidance =
        "Use google_search for general web lookups, current events, facts, articles, products, or anything outside "
        + "the user's connected accounts and memory. When you answer using google_search, cite the returned source URLs."

    public static func ask(
        _ prompt: String, brain: Brain, apiKey: String, baseURL: URL = GeminiProvider.defaultBaseURL
    ) async throws -> Answer {
        let endpoint = baseURL.appending(path: "models/\(brain.modelID):generateContent")
        let request = try request(prompt: prompt, brain: brain, apiKey: apiKey, endpoint: endpoint)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return try answer(data: data, status: (response as? HTTPURLResponse)?.statusCode)
    }

    /// A callable Chat tool that searches the public web via Gemini's Google Search grounding.
    public static func tool(
        apiKey: String,
        brain: Brain = .hydrogen,
        baseURL: URL = GeminiProvider.defaultBaseURL,
        search: (@Sendable (String) async throws -> Answer)? = nil
    ) -> ChatTool {
        ChatTool(
            name: toolName,
            description:
                "Search the public web with Google Search for current information, articles, facts, products, or "
                + "general questions. Use this as the default web search tool. Cite the returned source URLs.",
            parameters: [
                "query": "Search query or question to answer using Google Search"
            ]
        ) { arguments, _ in
            let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return ChatToolOutput(text: "Please provide a non-empty search query.")
            }
            do {
                let result: Answer =
                    if let search {
                        try await search(query)
                    } else {
                        try await ask(query, brain: brain, apiKey: apiKey, baseURL: baseURL)
                    }
                return ChatToolOutput(text: formatToolOutput(result))
            } catch let failure as Failure {
                return ChatToolOutput(text: "Google Search error: \(failure.localizedDescription)")
            } catch {
                return ChatToolOutput(text: "Google Search error: \(error.localizedDescription)")
            }
        }
    }

    static func formatToolOutput(_ answer: Answer) -> String {
        guard !answer.sources.isEmpty else { return answer.text }
        let sourceLines = answer.sources.map { "- \($0.title): \($0.url.absoluteString)" }
        return answer.text + "\n\nSources:\n" + sourceLines.joined(separator: "\n")
    }

    static func request(prompt: String, brain: Brain, apiKey: String, endpoint: URL) throws -> URLRequest {
        guard brain.isGemini else { throw Failure.unavailableModel }
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "tools": [["google_search": [String: String]()]],
        ])
        return request
    }

    static func answer(data: Data, status: Int?) throws -> Answer {
        guard let status, (200..<300).contains(status) else { throw Failure.rejected(status) }
        let candidate = try JSONDecoder().decode(Response.self, from: data).candidates?.first
        let text = candidate?.content?.parts?.filter { $0.thought != true }.compactMap(\.text).joined() ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noAnswer }

        let grounding = candidate?.groundingMetadata
        var seen = Set<URL>()
        let sources = (grounding?.groundingChunks ?? []).compactMap { chunk -> Source? in
            guard let web = chunk.web, let address = web.uri, let url = URL(string: address),
                url.scheme == "https", let host = url.host, seen.insert(url).inserted
            else { return nil }
            return Source(url: url, title: web.title ?? host)
        }
        return Answer(text: text, sources: sources, suggestionsHTML: grounding?.searchEntryPoint?.renderedContent)
    }

    private struct Response: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }

                let parts: [Part]?
            }

            struct Grounding: Decodable {
                struct Chunk: Decodable {
                    struct Web: Decodable {
                        let uri: String?
                        let title: String?
                    }

                    let web: Web?
                }

                struct EntryPoint: Decodable {
                    let renderedContent: String?
                }

                let groundingChunks: [Chunk]?
                let searchEntryPoint: EntryPoint?
            }

            let content: Content?
            let groundingMetadata: Grounding?
        }

        let candidates: [Candidate]?
    }
}
