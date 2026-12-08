import Foundation

/// Decisions shared by the app and notification delivery, independent of system notification APIs.
public enum AlertPolicy {
    public enum Device: String, Codable, Sendable {
        case mac, phone
    }

    /// Phone-written Posts must not also generate a phone push; recent Mac activity also suppresses it.
    public static func phonePushEnabled(writingDevice: Device, macLastUsed: Date?, now: Date) -> Bool {
        guard writingDevice == .mac else { return false }
        guard let macLastUsed, macLastUsed <= now else { return true }
        return now.timeIntervalSince(macLastUsed) > 120
    }

    /// An iPhone-written Post alerts locally only when no Mac was used in the preceding two minutes.
    public static func phoneLocalAlert(macLastUsed: Date?, now: Date) -> Bool {
        guard let macLastUsed, macLastUsed <= now else { return true }
        return now.timeIntervalSince(macLastUsed) > 120
    }

    /// How long after its last input the Mac keeps fetching. An iPhone that saw the Mac used up to two minutes ago
    /// leaves its Post's Alert to the Mac; the extra two minutes cover the Mac's 30-second fetch interval and the
    /// iPhone's upload, so a Post deferred just before the cut-off still reaches the Mac.
    public static let macFetchWindow: TimeInterval = 240

    /// The Mac app has no CloudKit push, so its sync engine never learns of other devices' records by itself. It
    /// fetches on a timer while it is, or was just, in use: the times an iPhone-written Post leaves its Alert to it.
    public static func macShouldFetchChanges(macLastUsed: Date?, now: Date) -> Bool {
        guard let macLastUsed else { return false }
        return now.timeIntervalSince(macLastUsed) <= macFetchWindow
    }

    /// A Mac-written Post alerts on the Mac only while the Mac is in use; otherwise its record enables the iPhone
    /// push instead (`phonePushEnabled`), so exactly one device alerts.
    public static func macLocalAlert(macLastUsed: Date?, now: Date) -> Bool {
        !phonePushEnabled(writingDevice: .mac, macLastUsed: macLastUsed, now: now)
    }

    /// The iPhone tells the Mac not to alert for its Post when Tejas saw it on the iPhone (Zwei in front) or the
    /// iPhone alerted for it itself.
    public static func phoneSuppressesMacAlert(phoneInFront: Bool, phoneAlertedLocally: Bool) -> Bool {
        phoneInFront || phoneAlertedLocally
    }

    /// Whether the Mac's source listener alerts for a Post: its own Post when the Mac decided to alert locally,
    /// another device's Post unless that device suppressed the Mac's Alert.
    public static func macShouldAlert(writtenByThisMac: Bool, macAlertsLocally: Bool, suppressedByPhone: Bool) -> Bool {
        writtenByThisMac ? macAlertsLocally : !suppressedByPhone
    }

    /// The Mac's Chat is in front only when Zwei is the active app and a Chat window is its main window: Zwei can be
    /// active with only Settings open, or just after its last window closed, and a Post must still alert then.
    public static func isChatInFront(appIsActive: Bool, chatWindowIsMain: Bool) -> Bool {
        appIsActive && chatWindowIsMain
    }

    /// The fallback text contains only the Workflow name, never the Post's contents.
    public static func title(workflowName: String?, isFailure: Bool, hasProposal: Bool) -> String {
        guard let workflowName, !workflowName.isEmpty else { return "Zwei" }
        if isFailure { return "\(workflowName): Run failed" }
        if hasProposal { return "\(workflowName): Proposal waiting" }
        return "\(workflowName) posted"
    }

    /// The badge follows the same Needs you items as the Chat tray.
    public static func needsYouCount(entries: [SourceEntry]) -> Int {
        let timeline = ChatTimeline(entries)
        return timeline.needsYouPosts.count + timeline.openProposals.count
    }

    /// Only known Posts can clear their Alerts. Redacted Posts are absent from the Chat fold, but their raw
    /// envelopes still identify delivered Alerts whose previews must disappear after Forget.
    public static func postsWhoseAlertsShouldClear(entries: [SourceEntry]) -> Set<EntryID> {
        let timeline = ChatTimeline(entries)
        return Set(entries.filter {
            $0.kind == .post && ($0.isForgotten || !timeline.isUnacknowledgedPost($0))
        }.map(\.id))
    }

    /// A Turn never alerts, and a Post is already visible while Zwei is in front.
    public static func shouldShowBanner(isPost: Bool, isForeground: Bool) -> Bool {
        isPost && !isForeground
    }
}
