import Foundation

/// Zwei's own `zwei://` links. `zwei://entry/<id>` opens the Chat at that Source entry, on iPhone and Mac; a
/// Reminder that came from the Chat carries one so its nudge leads back to the message (design note 0004 §8).
/// `zwei://oauth/…` stays the X sign-in callback.
public enum ZweiLink {
    public static let scheme = "zwei"

    /// The link that opens the Chat at `entry`.
    public static func entry(_ entry: EntryID) -> URL {
        URL(string: "\(scheme)://entry/\(entry.description)")!
    }

    /// The Source entry a `zwei://entry/<id>` link points at, or `nil` for any other URL.
    public static func entryID(from url: URL) -> EntryID? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "entry" else { return nil }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let uuid = UUID(uuidString: path) else { return nil }
        return EntryID(uuid)
    }
}
