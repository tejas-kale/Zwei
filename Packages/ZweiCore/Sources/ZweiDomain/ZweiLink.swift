import Foundation

/// A `zwei://` link that opens Zwei somewhere: today, a Source entry in the Chat (`zwei://entry/<id>`), which a
/// Reminder created from the Chat carries as its link back.
///
/// The same scheme carries X's OAuth callback (`zwei://oauth/x`), which the sign-in session takes itself; it is not a
/// ``ZweiLink``, so ``init(url:)`` returns `nil` for it and for anything else it does not know.
public enum ZweiLink: Hashable, Sendable {
    /// The Chat at this Source entry.
    case entry(EntryID)

    public static let scheme = "zwei"
    static let entryHost = "entry"

    /// Reads a `zwei://` link; `nil` for another scheme, another route or an entry ID that is not one.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.host?.lowercased() == Self.entryHost
        else { return nil }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true)
        guard segments.count == 1, let uuid = UUID(uuidString: String(segments[0])) else { return nil }
        self = .entry(EntryID(uuid))
    }

    /// The link itself, such as `zwei://entry/1F6C…`.
    public var url: URL {
        switch self {
        case .entry(let id):
            URL(string: "\(Self.scheme)://\(Self.entryHost)/\(id.rawValue.uuidString)")!
        }
    }
}
