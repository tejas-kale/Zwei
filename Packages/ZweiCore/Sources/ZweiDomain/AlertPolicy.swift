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

    /// A Turn never alerts, and a Post is already visible while Zwei is in front.
    public static func shouldShowBanner(isPost: Bool, isForeground: Bool) -> Bool {
        isPost && !isForeground
    }
}
