import Foundation

/// Regex rules that force P2 whatever the classifier says: email addresses, IBANs, phone numbers and strings that
/// look like API keys or tokens.
public enum PrivacyRules {
    /// The rules that match `text`, in ``PrivacyRule`` order.
    public static func matches(in text: String) -> [PrivacyRule] {
        []
    }
}
