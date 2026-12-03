import Foundation
import ZweiDomain

/// Builds Zwei's read-only Gmail ``ChatTool``s on top of any ``GmailClient``.
///
/// Read tools produce structured ``ItemDraft``s (one per email) alongside ``EmailCitation``s so the engine stores each
/// email as a Source entry with shared full text and renders one card per tool call.
public enum GmailTools {
    /// System-prompt guidance included when Gmail tools are registered.
    public static let citationGuidance =
        "When you answer using emails from Gmail, always list the sender, subject and date of each email you cite. "
        + "To read a PDF or text attachment, call gmail_read_attachment with the message ID and the attachment's file name."

    /// Returns the read-only Gmail tools: search messages, read message and read thread.
    public static func tools(client: any GmailClient) -> [ChatTool] {
        [
            searchTool(client: client),
            readMessageTool(client: client),
            readThreadTool(client: client),
            readAttachmentTool(client: client),
        ]
    }

    private static func searchTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_search",
            description:
                "Search the user's Gmail messages (read-only). Supports full Gmail search syntax: use 'in:sent' for emails sent by the user (e.g. 'in:sent newer_than:1d'), 'in:inbox' for received mail, 'from:...', 'to:...', 'newer_than:7d', etc. Returns matching messages with message ID, thread ID, sender, recipient, labels (e.g. SENT, INBOX), subject, date and snippet. Only treat messages with the SENT label as sent by the user. Always cite sender, subject and date for any emails used.",
            parameters: [
                "query": "Gmail search query (e.g. 'in:sent newer_than:1d', 'from:landlord', 'to:alice@example.com', 'newer_than:7d', or keywords)",
            ]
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
            return ChatToolOutput(
                text: lines.joined(separator: "\n\n"),
                items: results.map(itemDraft(from:))
            )
        }
    }

    private static func readMessageTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_read_message",
            description:
                "Read the full content of one Gmail message by its message ID (read-only). Returns details, a preview and an Item ID; call read_item(id, page) if you need more of the body. Always cite the sender, subject and date of the email in your answer.",
            parameters: [
                "message_id": "The Gmail message ID returned by gmail_search",
            ]
        ) { arguments in
            let id = arguments["message_id"] ?? ""
            let message = try await client.readMessage(id: id)
            return ChatToolOutput(
                text: format(message),
                items: [itemDraft(from: message)],
                citations: [message.citation]
            )
        }
    }

    private static func readThreadTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_read_thread",
            description:
                "Read all messages in a Gmail thread by its thread ID (read-only). Returns details, a preview and an Item ID for each message; call read_item(id, page) if you need more of a message's body. Always cite the sender, subject and date of each email used in your answer.",
            parameters: [
                "thread_id": "The Gmail thread ID returned by gmail_search",
            ]
        ) { arguments in
            let id = arguments["thread_id"] ?? ""
            let thread = try await client.readThread(id: id)
            guard !thread.messages.isEmpty else {
                return ChatToolOutput(text: "Gmail thread \(id) has no messages.")
            }
            let formatted = thread.messages.enumerated().map { index, message in
                "--- Message \(index + 1) of \(thread.messages.count) ---\n\(format(message))"
            }.joined(separator: "\n\n")
            return ChatToolOutput(
                text: formatted,
                items: thread.messages.map(itemDraft(from:)),
                citations: thread.messages.map(\.citation)
            )
        }
    }

    private static func readAttachmentTool(client: any GmailClient) -> ChatTool {
        ChatTool(
            name: "gmail_read_attachment",
            description:
                "Read the text of one attachment of a Gmail message (read-only): PDFs (their text layer) and plain-text files such as .txt, .csv or .ics. Returns details, a preview and an Item ID; call read_item(id, page) for more of the text. Scanned PDFs and images have no text to read. Cite the email the attachment came from.",
            parameters: [
                "message_id": "The Gmail message ID the attachment belongs to",
                "attachment_name": "The attachment's file name as listed on the message (e.g. invoice.pdf)",
            ]
        ) { arguments in
            let messageID = (arguments["message_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let requested = (arguments["attachment_name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !messageID.isEmpty else {
                return ChatToolOutput(text: "Please provide the Gmail message ID.")
            }
            let message = try await client.readMessage(id: messageID)
            let named = message.attachments.filter { !$0.attachmentID.isEmpty }
            guard !named.isEmpty else {
                return ChatToolOutput(text: "Gmail message \(messageID) has no attachments.")
            }
            let listed = named.map(\.name).joined(separator: ", ")
            let attachment: GmailAttachment
            if requested.isEmpty, named.count == 1 {
                attachment = named[0]
            } else if let exact = named.first(where: { $0.name.caseInsensitiveCompare(requested) == .orderedSame })
                ?? named.first(where: { !requested.isEmpty && $0.name.localizedCaseInsensitiveContains(requested) })
            {
                attachment = exact
            } else {
                return ChatToolOutput(text: "No attachment named '\(requested)' on this message. Its attachments: \(listed).")
            }
            guard AttachmentText.isReadable(mimeType: attachment.mimeType, name: attachment.name) else {
                return ChatToolOutput(
                    text: "\(attachment.name) (\(attachment.mimeType)) is not a PDF or text file, so its contents cannot be read.")
            }
            if let size = attachment.sizeBytes, size > AttachmentText.maxBytes {
                return ChatToolOutput(text: "\(attachment.name) is too large to read (over 25 MB).")
            }
            let data = try await client.attachmentData(messageID: messageID, attachmentID: attachment.attachmentID)
            guard let text = AttachmentText.text(from: data, mimeType: attachment.mimeType, name: attachment.name) else {
                return ChatToolOutput(
                    text: "\(attachment.name) has no text layer to read (it may be a scanned document or an image).")
            }
            let subject = message.subject.isEmpty ? "(No subject)" : message.subject
            let draft = ItemDraft(
                service: .gmail,
                kind: .attachment,
                serviceID: "\(message.id)/attachment/\(attachment.name)",
                title: attachment.name,
                subtitle: [subject, message.sender].filter { !$0.isEmpty }.joined(separator: " · "),
                details: [
                    ItemDetail(label: "Attachment of", value: subject),
                    ItemDetail(label: "From", value: message.sender),
                    ItemDetail(label: "Date", value: message.date),
                    ItemDetail(label: "Message ID", value: message.id),
                    ItemDetail(label: "Type", value: attachment.mimeType),
                ],
                preview: ItemPreview.make(from: text),
                fullText: text,
                url: messageURL(id: message.id)
            )
            return ChatToolOutput(text: text, items: [draft], citations: [message.citation])
        }
    }

    private static func messageURL(id: String) -> URL? {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return URL(string: "https://mail.google.com/mail/u/0/#all/\(encoded)")
    }

    private static func itemDraft(from summary: GmailMessageSummary) -> ItemDraft {
        var details: [ItemDetail] = [
            ItemDetail(label: "From", value: summary.sender),
        ]
        if !summary.recipients.isEmpty {
            details.append(ItemDetail(label: "To", value: summary.recipients))
        }
        details.append(ItemDetail(label: "Date", value: summary.date))
        if !summary.labelIDs.isEmpty {
            details.append(ItemDetail(label: "Labels", value: summary.labelIDs.joined(separator: ", ")))
        }
        details.append(ItemDetail(label: "Message ID", value: summary.id))
        details.append(ItemDetail(label: "Thread ID", value: summary.threadID))

        let title = summary.subject.isEmpty ? "(No subject)" : summary.subject
        let subtitle = [summary.sender, summary.date].filter { !$0.isEmpty }.joined(separator: " · ")
        return ItemDraft(
            service: .gmail,
            kind: .email,
            serviceID: summary.id,
            title: title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            details: details,
            preview: ItemPreview.make(from: summary.snippet),
            fullText: summary.snippet,
            url: messageURL(id: summary.id)
        )
    }

    private static func itemDraft(from message: GmailMessage) -> ItemDraft {
        var details: [ItemDetail] = [
            ItemDetail(label: "From", value: message.sender),
        ]
        if !message.recipients.isEmpty {
            details.append(ItemDetail(label: "To", value: message.recipients.joined(separator: ", ")))
        }
        details.append(ItemDetail(label: "Date", value: message.date))
        details.append(ItemDetail(label: "Message ID", value: message.id))
        details.append(ItemDetail(label: "Thread ID", value: message.threadID))

        let title = message.subject.isEmpty ? "(No subject)" : message.subject
        let subtitle = [message.sender, message.date].filter { !$0.isEmpty }.joined(separator: " · ")
        let attachments = message.attachments.map {
            ItemAttachment(name: $0.name, mimeType: $0.mimeType, sizeBytes: $0.sizeBytes, reference: $0.attachmentID)
        }
        return ItemDraft(
            service: .gmail,
            kind: .email,
            serviceID: message.id,
            title: title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            details: details,
            preview: ItemPreview.make(from: message.body, fallback: message.snippet),
            fullText: message.body,
            url: messageURL(id: message.id),
            attachments: attachments
        )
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
        if !message.attachments.isEmpty {
            headerLines.append("Attachments: " + message.attachments.map { "\($0.name) (\($0.mimeType))" }.joined(separator: ", "))
        }
        return headerLines.joined(separator: "\n") + "\n\n\(message.body)"
    }
}
