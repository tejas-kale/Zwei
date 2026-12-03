import Foundation
import ZweiDomain
import Synchronization

/// An in-memory fake ``GmailClient`` for engine tests and SwiftUI previews.
///
/// Records every search, message read and thread read call so tests can assert on what the engine requested.
public final class FakeGmailClient: GmailClient, Sendable {
    private struct State {
        var messages: [GmailMessage]
        var attachments: [String: Data]
        var searchCalls: [(query: String, maxResults: Int)] = []
        var readMessageCalls: [String] = []
        var readThreadCalls: [String] = []
    }

    private let state: Mutex<State>

    /// - Parameter attachments: attachment bytes by attachment ID.
    public init(messages: [GmailMessage] = [], attachments: [String: Data] = [:]) {
        state = Mutex(State(messages: messages, attachments: attachments))
    }

    public func attachmentData(messageID: String, attachmentID: String) async throws -> Data {
        guard let data = state.withLock({ $0.attachments[attachmentID] }) else {
            throw GmailError.apiError(404, "Attachment not found")
        }
        return data
    }

    public var searchQueries: [String] { state.withLock { $0.searchCalls.map(\.query) } }
    public var readMessageIDs: [String] { state.withLock { $0.readMessageCalls } }
    public var readThreadIDs: [String] { state.withLock { $0.readThreadCalls } }

    public func searchMessages(query: String, maxResults: Int) async throws -> [GmailMessageSummary] {
        let matches = state.withLock { s -> [GmailMessage] in
            s.searchCalls.append((query: query, maxResults: maxResults))
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return Array(s.messages.prefix(maxResults)) }
            let terms = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map { term -> String in
                let str = String(term)
                // Strip common Gmail operators like `from:` or `subject:` for simple fixture matching.
                if let colon = str.firstIndex(of: ":") {
                    return String(str[str.index(after: colon)...])
                }
                return str
            }.filter { !$0.isEmpty }
            return Array(
                s.messages.filter { msg in
                    let haystack = "\(msg.sender) \(msg.subject) \(msg.date) \(msg.snippet) \(msg.body)".lowercased()
                    return terms.allSatisfy { haystack.contains($0) }
                }.prefix(maxResults))
        }
        return matches.map {
            GmailMessageSummary(
                id: $0.id, threadID: $0.threadID, sender: $0.sender, subject: $0.subject,
                date: $0.date, snippet: $0.snippet.isEmpty ? String($0.body.prefix(120)) : $0.snippet)
        }
    }

    public func readMessage(id: String) async throws -> GmailMessage {
        let message = state.withLock { s -> GmailMessage? in
            s.readMessageCalls.append(id)
            return s.messages.first { $0.id == id }
        }
        guard let message else { throw GmailError.messageNotFound(id) }
        return message
    }

    public func readThread(id: String) async throws -> GmailThread {
        let messages = state.withLock { s -> [GmailMessage] in
            s.readThreadCalls.append(id)
            return s.messages.filter { $0.threadID == id }
        }
        guard !messages.isEmpty else { throw GmailError.threadNotFound(id) }
        return GmailThread(id: id, messages: messages)
    }
}
