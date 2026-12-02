import Foundation
import ZweiDomain

/// Persistence for Google Calendar `syncToken` cursors, keyed by calendar ID.
///
/// Implementations may store tokens per-device (e.g. in `SourceStore.localValue`) or in memory for tests.
public protocol CalendarSyncTokenStore: Sendable {
    func syncToken(for calendarID: String) async throws -> String?
    func saveSyncToken(_ token: String?, for calendarID: String) async throws
}

/// In-memory ``CalendarSyncTokenStore`` for tests and previews.
public actor InMemoryCalendarSyncTokenStore: CalendarSyncTokenStore {
    private var tokens: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.tokens = initial
    }

    public func syncToken(for calendarID: String) async throws -> String? {
        tokens[calendarID]
    }

    public func saveSyncToken(_ token: String?, for calendarID: String) async throws {
        if let token, !token.isEmpty {
            tokens[calendarID] = token
        } else {
            tokens.removeValue(forKey: calendarID)
        }
    }
}

/// Polls Google Calendar with `syncToken`, persists the updated cursor, and maps events to ``ItemDraft``s.
public struct CalendarPoller: Sendable {
    public struct PollResult: Hashable, Sendable {
        public let page: CalendarSyncPage
        public let items: [ItemDraft]

        public init(page: CalendarSyncPage, items: [ItemDraft]) {
            self.page = page
            self.items = items
        }
    }

    private let client: any CalendarClient
    private let tokenStore: any CalendarSyncTokenStore

    public init(client: any CalendarClient, tokenStore: any CalendarSyncTokenStore) {
        self.client = client
        self.tokenStore = tokenStore
    }

    /// Runs one `syncToken` poll for `calendarID`, saves the returned `nextSyncToken`, and returns the events as
    /// ``ItemDraft``s.
    public func poll(calendarID: String = "primary") async throws -> PollResult {
        let currentToken = try await tokenStore.syncToken(for: calendarID)
        let page = try await client.syncEvents(calendarID: calendarID, syncToken: currentToken)
        if let next = page.nextSyncToken {
            try await tokenStore.saveSyncToken(next, for: calendarID)
        }
        let items = page.events.map(CalendarTools.itemDraft(from:))
        return PollResult(page: page, items: items)
    }
}
