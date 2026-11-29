import Foundation

/// Regex rules that force P2 whatever the classifier says: email addresses, IBANs, phone numbers and strings that
/// look like API keys or tokens. They err towards matching: a false P2 costs a weaker model, a missed one leaks.
public enum PrivacyRules {
    /// The rules that match `text`, in ``PrivacyRule`` order.
    public static func matches(in text: String) -> [PrivacyRule] {
        let ibans = ibanRanges(in: text)
        // An IBAN's digit groups would also read as a phone number.
        var withoutIBANs = text
        for range in ibans.reversed() { withoutIBANs.replaceSubrange(range, with: " ") }
        return PrivacyRule.allCases.filter { rule in
            switch rule {
            case .emailAddress: text.contains(email)
            case .iban: !ibans.isEmpty
            case .phoneNumber: containsPhoneNumber(withoutIBANs)
            case .keyLikeString: keyPatterns.contains { text.contains($0) } || containsGenericKey(text)
            }
        }
    }

    nonisolated(unsafe) private static let email = /[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/

    // MARK: IBAN

    /// A country code, two check digits and 11 to 30 letters or digits, optionally in groups; then the ISO 13616
    /// mod-97 check, so ordinary codes are not mistaken for IBANs.
    nonisolated(unsafe) private static let ibanCandidate = /\b[A-Z]{2}[0-9]{2}(?: ?[A-Z0-9]){11,30}/

    private static func ibanRanges(in text: String) -> [Range<String.Index>] {
        text.matches(of: ibanCandidate).compactMap { match in
            let compact = Array(match.output.filter { $0 != " " })
            // A greedy match may run into a following word, so try every length an IBAN can have.
            return (15...min(34, compact.count)).contains { isValidIBAN(compact.prefix($0)) } ? match.range : nil
        }
    }

    private static func isValidIBAN(_ characters: ArraySlice<Character>) -> Bool {
        let rearranged = characters.dropFirst(4) + characters.prefix(4)
        var remainder = 0
        for character in rearranged {
            let value: Int
            if let digit = character.wholeNumberValue {
                value = digit
            } else if let ascii = character.asciiValue, character.isUppercase {
                value = Int(ascii) - 55  // A = 10
            } else {
                return false
            }
            remainder = (value < 10 ? remainder * 10 + value : remainder * 100 + value) % 97
        }
        return remainder == 1
    }

    // MARK: Phone numbers

    /// International (`+49 …`), national with a trunk zero (`030 …`, `(020) …`) or North American (`555-123-4567`)
    /// numbers. Dots are not separators, so dates and versions do not match.
    nonisolated(unsafe) private static let phoneCandidate = /(?:\+|\(0|\b0)[0-9 ()\-]{6,}[0-9]/
    nonisolated(unsafe) private static let northAmerican = /\b[0-9]{3}[\- ][0-9]{3}[\- ][0-9]{4}\b/

    private static func containsPhoneNumber(_ text: String) -> Bool {
        text.contains(northAmerican)
            || text.matches(of: phoneCandidate).contains { (9...15).contains($0.output.filter(\.isNumber).count) }
    }

    // MARK: Keys and tokens

    nonisolated(unsafe) private static let keyPatterns: [Regex<Substring>] = [
        /\b(?:sk|pk|rk)-[A-Za-z0-9_\-]{16,}/,  // OpenAI, OpenRouter, Anthropic, Stripe
        /\bgh[pousr]_[A-Za-z0-9]{20,}/,  // GitHub
        /\bgithub_pat_[A-Za-z0-9_]{20,}/,
        /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,  // AWS access key ids
        /\bAIza[0-9A-Za-z_\-]{30,}/,  // Google
        /\bxox[abprs]-[A-Za-z0-9\-]{10,}/,  // Slack
        /\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\./,  // JWTs
        /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
    ]

    /// Any run of 32 or more key characters that mixes letters and digits, as random keys do.
    nonisolated(unsafe) private static let longToken = /[A-Za-z0-9_\-+=]{32,}/

    private static func containsGenericKey(_ text: String) -> Bool {
        text.matches(of: longToken).contains { match in
            match.output.contains(where: \.isNumber) && match.output.contains(where: \.isLetter)
        }
    }
}
