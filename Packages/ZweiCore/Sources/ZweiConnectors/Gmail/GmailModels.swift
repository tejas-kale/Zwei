import Foundation
import ZweiDomain

/// A lightweight summary of one Gmail message, returned by search and recent-message listings.
public struct GmailMessageSummary: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public let threadID: String
    public var sender: String
    public var recipients: String
    public var subject: String
    public var date: String
    public var snippet: String
    public var labelIDs: [String]

    public init(
        id: String,
        threadID: String,
        sender: String,
        recipients: String = "",
        subject: String,
        date: String,
        snippet: String,
        labelIDs: [String] = []
    ) {
        self.id = id
        self.threadID = threadID
        self.sender = sender
        self.recipients = recipients
        self.subject = subject
        self.date = date
        self.snippet = snippet
        self.labelIDs = labelIDs
    }
}

/// Metadata for one attachment on a Gmail message. Attachment bytes are never downloaded or stored.
public struct GmailAttachment: Hashable, Codable, Sendable {
    public var name: String
    public var mimeType: String
    public var sizeBytes: Int?
    public var attachmentID: String

    public init(name: String, mimeType: String, sizeBytes: Int? = nil, attachmentID: String) {
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.attachmentID = attachmentID
    }
}

/// One full Gmail message, decoded to plain text with its key headers.
public struct GmailMessage: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public let threadID: String
    public var sender: String
    public var recipients: [String]
    public var subject: String
    public var date: String
    public var snippet: String
    public var body: String
    public var attachments: [GmailAttachment]

    public init(
        id: String, threadID: String, sender: String, recipients: [String] = [], subject: String, date: String,
        snippet: String = "", body: String, attachments: [GmailAttachment] = []
    ) {
        self.id = id
        self.threadID = threadID
        self.sender = sender
        self.recipients = recipients
        self.subject = subject
        self.date = date
        self.snippet = snippet
        self.body = body
        self.attachments = attachments
    }

    public var citation: EmailCitation {
        EmailCitation(messageID: id, sender: sender, subject: subject, date: date)
    }
}

/// A Gmail thread: its identifier and messages in chronological order.
public struct GmailThread: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public var messages: [GmailMessage]

    public init(id: String, messages: [GmailMessage]) {
        self.id = id
        self.messages = messages
    }
}

/// Errors from Gmail OAuth or the Gmail API. Never includes tokens in error messages.
public enum GmailError: Error, Hashable, Sendable, LocalizedError {
    case notConnected
    case missingClientID
    case stateMismatch
    case missingAuthorizationCode
    case authorizationCancelled
    case authorizationFailed(String)
    case sessionExpired
    case tokenExchangeFailed(Int)
    case tokenRefreshFailed(Int)
    case apiError(Int, String)
    case messageNotFound(String)
    case threadNotFound(String)
    case missingScope(String)
    case keychainError(Int32)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "Gmail is not connected. Connect your account in Settings."
        case .missingClientID: "Enter a Google OAuth Client ID in Settings before connecting Gmail."
        case .stateMismatch: "Gmail sign-in failed: OAuth state did not match."
        case .missingAuthorizationCode: "Gmail sign-in did not return an authorisation code."
        case .authorizationCancelled: "Gmail sign-in was cancelled."
        case .authorizationFailed(let detail): "Gmail sign-in failed: \(detail)"
        case .sessionExpired: "Your Gmail session expired. Please reconnect Gmail in Settings."
        case .tokenExchangeFailed(let status): "Gmail token exchange failed (HTTP \(status))."
        case .tokenRefreshFailed(let status): "Gmail token refresh failed (HTTP \(status))."
        case .apiError(let status, let detail): "Gmail request failed (HTTP \(status)): \(detail)"
        case .messageNotFound(let id): "Gmail message not found: \(id)"
        case .threadNotFound(let id): "Gmail thread not found: \(id)"
        case .missingScope(let scope):
            "Google account is missing the required scope (\(scope)). Reconnect Google in Settings to grant access."
        case .keychainError(let status): "Keychain error (\(status))."
        }
    }
}

/// Read-only access to the user's Gmail. No send, draft, modify or delete operations exist on this protocol.
///
/// Reused by both the chat engine's Gmail tools (#10) and the email summary comparison screen (#11).
public protocol GmailClient: Sendable {
    func searchMessages(query: String, maxResults: Int) async throws -> [GmailMessageSummary]
    func readMessage(id: String) async throws -> GmailMessage
    func readThread(id: String) async throws -> GmailThread
    func pollWatch(query: String, cursor: String?) async throws -> WatchPollBatch
    /// The bytes of one attachment of a message, by the attachment ID from ``readMessage(id:)``.
    func attachmentData(messageID: String, attachmentID: String) async throws -> Data
}

public extension GmailClient {
    func attachmentData(messageID: String, attachmentID: String) async throws -> Data {
        throw GmailError.apiError(0, "Attachments are unavailable")
    }

    func pollWatch(query: String, cursor: String?) async throws -> WatchPollBatch {
        throw GmailError.apiError(0, "Watch polling is unavailable")
    }
    /// Lists the user's most recent messages (used by the summary comparison screen).
    func listRecentMessages(maxResults: Int = 20) async throws -> [GmailMessageSummary] {
        try await searchMessages(query: "", maxResults: maxResults)
    }
}

/// All message IDs changed since a Gmail history cursor and the resulting cursor.
public struct GmailHistoryPage: Hashable, Sendable {
    public var messageIDs: [String]
    public var cursor: String
    public init(messageIDs: [String], cursor: String) {
        self.messageIDs = messageIDs
        self.cursor = cursor
    }
}
