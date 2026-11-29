import Foundation
import ZweiDomain

/// Builds Zwei's read-only Gmail ``ChatTool``s on top of any ``GmailClient``.
///
/// Every Gmail tool declares `outputTier: .p2`, so reading or searching mail immediately taints the chat P2.
/// Read tools also return structured ``EmailCitation``s (sender, subject, date) that the engine attaches to the reply.
public enum GmailTools {
    /// System-prompt guidance included when Gmail tools are registered.
    public static let citationGuidance =
        "When you answer using emails from Gmail, always list the sender, subject and date of each email you used."

    /// Returns the read-only Gmail tools: search messages, read message and read thread.
    public static func tools(client: any GmailClient) -> [ChatTool] {
        [
            searchTool(client: client),
            readMessageTool(client: client),
            readThreadTool(client: client),
        ]
    }

    private static func searchTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_search",
            description:
                "Search the user's Gmail messages (read-only). Supports full Gmail search syntax: use 'in:sent' for emails sent by the user (e.g. 'in:sent newer_than:1d'), 'in:inbox' for received mail, 'from:...', 'to:...', 'newer_than:7d', etc. Returns matching messages with message ID, thread ID, sender, recipient, labels (e.g. SENT, INBOX), subject, date and snippet. Only treat messages with the SENT label as sent by the user. Always cite sender, subject and date for any emails used.",
            parameters: [
                "query": "Gmail search query (e.g. 'in:sent newer_than:1d', 'from:landlord', 'to:alice@example.com', 'newer_than:7d', or keywords)",
            ],
            outputTier: .p2
        ) { arguments in
            let query = arguments["query"] ?? ""
            let results = try await client.searchMessages(query: query, maxResults: 10)
            guard !results.isEmpty else {
                return ChatToolOutput(text: "No Gmail messages matched query: \(query)")
            }
            let lines = results.enumerated().map { index, item in
                var fields = [
                    "[\(index + 1)] Message ID: \(item.id)",
                    "Thread ID: \(item.threadID)",
                    "From: \(item.sender)",
                ]
                if !item.recipients.isEmpty {
                    fields.append("To: \(item.recipients)")
                }
                if !item.labelIDs.isEmpty {
                    fields.append("Labels: \(item.labelIDs.joined(separator: ", "))")
                }
                fields.append("Subject: \(item.subject)")
                fields.append("Date: \(item.date)")
                fields.append("Snippet: \(item.snippet)")
                return fields.joined(separator: "\n")
            }
            return ChatToolOutput(text: lines.joined(separator: "\n\n"))
        }
    }

    private static func readMessageTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_read_message",
            description:
                "Read the full content of one Gmail message by its message ID (read-only). Always cite the sender, subject and date of the email in your answer.",
            parameters: [
                "message_id": "The Gmail message ID returned by gmail_search",
            ],
            outputTier: .p2
        ) { arguments in
            let id = arguments["message_id"] ?? ""
            let message = try await client.readMessage(id: id)
            return ChatToolOutput(text: format(message), citations: [message.citation])
        }
    }

    private static func readThreadTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_read_thread",
            description:
                "Read all messages in a Gmail thread by its thread ID (read-only). Always cite the sender, subject and date of each email used in your answer.",
            parameters: [
                "thread_id": "The Gmail thread ID returned by gmail_search",
            ],
            outputTier: .p2
        ) { arguments in
            let id = arguments["thread_id"] ?? ""
            let thread = try await client.readThread(id: id)
            let formatted = thread.messages.enumerated().map { index, message in
                "--- Message \(index + 1) of \(thread.messages.count) ---\n\(format(message))"
            }.joined(separator: "\n\n")
            return ChatToolOutput(text: formatted, citations: thread.messages.map(\.citation))
        }
    }

    private static func format(_ message: GmailMessage) -> String {
        var headerLines = [
            "Message ID: \(message.id)",
            "Thread ID: \(message.threadID)",
            "From: \(message.sender)",
        ]
        if !message.recipients.isEmpty {
            headerLines.append("To: \(message.recipients.joined(separator: ", "))")
        }
        headerLines.append("Subject: \(message.subject)")
        headerLines.append("Date: \(message.date)")
        return headerLines.joined(separator: "\n") + "\n\n\(message.body)"
    }
}
