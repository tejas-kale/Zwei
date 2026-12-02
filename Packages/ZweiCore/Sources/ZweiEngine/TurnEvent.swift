import Foundation
import ZweiDomain

/// Source entry ids inside ZweiEngine, where PiDurableKit has an `EntryID` of its own.
typealias SourceEntryID = ZweiDomain.EntryID

/// The reply of the Turn in flight on this device. It is not in Source until the Turn ends.
public struct InFlightReply: Hashable, Sendable {
    /// The Turn's message.
    public let message: ZweiDomain.EntryID
    /// The model running the Turn.
    public let author: ModelID
    /// The text so far.
    public var text: String
}

/// What the Turn runner tells views. Views fold these onto a window of Source they read themselves; Source is the
/// truth, these only say what changed.
///
/// Views should `default:` over cases they do not render.
public enum TurnEvent: Sendable, Hashable {
    /// A new Source entry: your message, a reply as its Turn ends (completed, stopped or failed), or an entry written
    /// elsewhere (sync, later modules). It may sort before entries already shown.
    case entryAdded(SourceEntry)
    /// A Turn started (on send or Retry); its reply streams with ``replyDelta(message:_:)``.
    case replyStarted(InFlightReply)
    /// More reply text: append it. Deltas are a preview; the reply entry carries the whole text when the Turn ends.
    case replyDelta(message: ZweiDomain.EntryID, String)
    /// The reply's text so far changed other than by growing: replace it.
    case replyRewritten(message: ZweiDomain.EntryID, String)
    /// The Turn's reply entry is in Source (and was sent as ``entryAdded(_:)``); the reply is no longer in flight.
    case replyEnded(message: ZweiDomain.EntryID)
    /// A tool was called during the Turn of `turn`.
    case toolCalled(turn: ZweiDomain.EntryID, name: String)
    /// What is missing from setup changed (Gmail or X connections). Sent on subscribe and whenever it changes.
    case setupStatusChanged([SetupGap])
}

/// The runner's watchdog on every provider call (kit issue 4: the kit's own HTTP timeout is an hour). A call that
/// streams nothing for `idle`, or runs longer than `total`, is aborted and its reply fails with
/// ``ReplyFailure/timedOut``.
public struct CallTimeout: Sendable, Hashable {
    public var idle: Duration
    public var total: Duration

    public init(idle: Duration, total: Duration) {
        self.idle = idle
        self.total = total
    }

    /// 60 s without progress (Gemini thinks before it streams), 5 minutes in all.
    public static let standard = CallTimeout(idle: .seconds(60), total: .seconds(300))
}

public enum TurnError: Error, Hashable, Sendable {
    /// A Turn is already running on this device; stop it first.
    case replyInProgress
    /// Retry needs this device's last message to have a stopped or failed reply.
    case nothingToRetry
    /// Another runner in this process already has this Zwei file open (kit issue 5).
    case workingStateInUse(URL)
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
