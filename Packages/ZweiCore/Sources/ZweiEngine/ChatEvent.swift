import Foundation
import ZweiDomain

/// What the engine tells views. Views keep no state of their own beyond folding these events; every change to a
/// chat or message reaches them through this stream.
///
/// Later tickets add cases (the chat's tier, tool calls, approval requests). Views should `default:` over cases
/// they do not render.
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
    /// The label of the message being typed in a chat changed: a fresh classification or the user's flip. The chip
    /// shows `label`.
    case draftLabelChanged(ChatID, DraftLabel)
    /// The chat's tier rose (a P2 message or tool result tainted it). It never falls; the chat list's summaries carry
    /// it too. A P2 chat shows the P2 banner.
    case chatTierRaised(ChatID, Tier)
    /// A P2 reply's next call would go to OpenRouter: show the approval card. The reply waits for
    /// ``ChatEngine/approve(_:)`` or ``ChatEngine/deny(_:)``.
    case approvalRequested(ApprovalRequest)
    /// The approval request was answered, or its reply stopped: remove the card.
    case approvalEnded(ApprovalID)
    /// The Mac's LM Studio reachability changed. Sent on subscribe and after each reachability check.
    case macReachabilityChanged(MacReachability)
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
    /// Lowering a draft's label from P2 needs the user's confirmation.
    case lowerLabelNeedsConfirmation(ChatID)
    /// Rules force this draft to P2; it cannot be lowered.
    case labelForcedByRules(ChatID)
    /// The chat has no labelled draft to flip; label it first.
    case noDraftLabel(ChatID)
    /// Asking a stronger model needs the chat to end with a settled reply.
    case nothingToAskAgain(ChatID)
    /// Routing has no stronger model for the chat's last message (a P2 message, or no OpenRouter models).
    case noStrongerModel(ChatID)
    /// No reply waits for this approval: it was answered already, or its reply stopped. An approval covers one call.
    case noPendingApproval(ApprovalID)
}

/// Something not set up that routing would use, as the app shows it.
public enum SetupGap: Sendable, Hashable {
    /// The app lacks Apple's Private Cloud Compute entitlement.
    case privateCloudComputeEntitlement
    /// No LM Studio address or model is configured for the Mac step in P2 routing.
    case macModelNotConfigured

    /// What is missing.
    public var title: String {
        switch self {
        case .privateCloudComputeEntitlement: "No Private Cloud Compute entitlement"
        case .macModelNotConfigured: "No Mac model configured"
        }
    }

    /// What routing does without it.
    public var fallback: String {
        switch self {
        case .privateCloudComputeEntitlement:
            "P0 and P1 chats go straight to OpenRouter, with zero data retention. P2 chats stay on-device "
                + "(or on your Mac when reachable), and reach OpenRouter only when you approve each call."
        case .macModelNotConfigured:
            "P2 chats that exceed on-device limits skip the Mac and go to Private Cloud Compute, or to OpenRouter "
                + "only when you approve each call."
        }
    }
}
