import CryptoKit
import Foundation

/// What a Watch Workflow watches (§5.13–5.14): one service, a plain sentence for you ("Emails from Anna to me") and
/// the service's own filter (`from:anna to:me`) that code applies to what the poll finds, at no Gemini cost.
public struct WatchSpec: Hashable, Codable, Sendable {
    /// Gmail, Calendar and GitHub only: X charges per read.
    public static let supportedServices: [String] = ["gmail", "calendar", "github"]

    public var service: String
    public var sentence: String
    public var filter: String

    public init(service: String, sentence: String, filter: String) {
        self.service = service.lowercased().trimmingCharacters(in: .whitespaces)
        self.sentence = sentence
        self.filter = filter
    }

    public var isSupported: Bool { Self.supportedServices.contains(service) }
}


/// One Item version that a completed Watch Run handled.
public struct WatchHandled: Hashable, Codable, Sendable {
    public var key: String
    public var version: String
    public init(key: String, version: String) { self.key = key; self.version = version }
}

/// Progress stored with a Workflow's claim after a successful Run.
public struct WatchState: Hashable, Codable, Sendable {
    public var cursor: String?
    public var handled: [WatchHandled]
    public var service: String?
    public var filter: String?
    public var lastMacPollAt: Date?
    public init(cursor: String? = nil, handled: [WatchHandled] = [], service: String? = nil, filter: String? = nil) {
        self.cursor = cursor
        self.handled = handled
        self.service = service
        self.filter = filter
    }
}
