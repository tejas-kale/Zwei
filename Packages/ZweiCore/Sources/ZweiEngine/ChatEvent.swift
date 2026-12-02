import Foundation
import ZweiDomain

/// What the engine tells views. Views keep no state of their own beyond folding these events; every change to a
/// chat or message reaches them through this stream.
///
/// Views should `default:` over cases they do not render.
public enum ChatEvent: Sendable, Hashable {
    /// The whole chat list, newest first. Sent on subscribe and after every create, rename, delete or new message.
    case chatListChanged([ChatSummary])
    /// A chat was deleted; drop its messages.
    case chatDeleted(ChatID)
    /// A new message: the user's message on send, or the assistant's reply as soon as it starts (status
    /// `.streaming`, empty text, author set to the model the engine called).
    case messageAdded(ChatMessage)
    /// More reply text. Append it to the message's text. Deltas are a preview: the last chunk may arrive only with
    /// the settling ``messageUpdated(_:)``, whose text is the whole reply.
    case replyDelta(ChatID, MessageID, String)
    /// A message changed as a whole: a reply settled (complete, stopped or failed, with its final text and the model
    /// that actually answered), or a retry put a reply back to `.streaming` with empty text. Replace the message.
    case messageUpdated(ChatMessage)
    /// A tool was invoked while answering a turn in `chat`.
    case toolCalled(chat: ChatID, name: String)
    /// What is missing from setup changed (Gmail or X connections). Sent on subscribe and whenever it changes.
    case setupStatusChanged([SetupGap])
}

/// The engine's watchdog on every provider call (kit issue 4: the kit's own HTTP timeout is an hour, and Apple's
/// models ignore it). A call that streams nothing for `idle`, or runs longer than `total`, is aborted and its
/// reply fails with ``ReplyFailure/timedOut``.
public struct CallTimeout: Sendable, Hashable {
    public var idle: Duration
    public var total: Duration

    public init(idle: Duration, total: Duration) {
        self.idle = idle
        self.total = total
    }

    /// 30 s without progress, 3 minutes in all.
    public static let standard = CallTimeout(idle: .seconds(30), total: .seconds(180))
}

public enum ChatEngineError: Error, Hashable, Sendable {
    case chatNotFound(ChatID)
    /// The chat already has a reply being written; stop it first.
    case replyInProgress(ChatID)
    /// Retry needs the chat's last message to be a stopped or failed reply.
    case nothingToRetry(ChatID)
    /// Another engine in this process already has this working-state file open (kit issue 5).
    case workingStateInUse(URL)
    /// The configured model needs Apple's Foundation Models, which this platform lacks.
    case providerUnavailable(String)
}

/// A connection that is not set up, as the app shows it.
public enum SetupGap: Sendable, Hashable, CaseIterable {
    /// Gmail is not connected.
    case gmailNotConnected
    /// X is not connected.
    case xNotConnected

    /// What is missing.
    public var title: String {
        switch self {
        case .gmailNotConnected: "Gmail not connected"
        case .xNotConnected: "X not connected"
        }
    }

    /// What is unavailable without it.
    public var fallback: String {
        switch self {
        case .gmailNotConnected:
            "Gmail search and reading are unavailable until you connect Gmail in Settings."
        case .xNotConnected:
            "X search, user posts, bookmarks and lists are unavailable until you connect X in Settings."
        }
    }
}
