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

    public static func ask(_ prompt: String, brain: Brain, apiKey: String) async throws -> Answer {
        let endpoint = GeminiProvider.defaultBaseURL.appending(path: "models/\(brain.modelID):generateContent")
        let request = try request(prompt: prompt, brain: brain, apiKey: apiKey, endpoint: endpoint)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return try answer(data: data, status: (response as? HTTPURLResponse)?.statusCode)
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
