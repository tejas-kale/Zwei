import Foundation
import Synchronization

/// An in-memory fake ``CalendarClient`` for unit tests, engine tests and SwiftUI previews.
///
/// Supports time-range and query filtering, event lookup, and `syncToken` incremental polling (including simulated
/// token invalidation / 410 Gone recovery).
public final class FakeCalendarClient: CalendarClient, Sendable {
    public struct ListCall: Hashable, Sendable {
        public let calendarID: String
        public let timeMin: Date?
        public let timeMax: Date?
        public let query: String?
        public let maxResults: Int
    }

    public struct SyncCall: Hashable, Sendable {
        public let calendarID: String
        public let syncToken: String?
    }

    private struct RevisionEntry {
        let revision: Int
        let event: CalendarEvent
    }

    private struct State {
        var events: [String: CalendarEvent] = [:]
        var eventOrder: [String] = []
        var revision: Int = 0
        var changelog: [RevisionEntry] = []
        var validTokens: [String: Int] = [:]
        var listCalls: [ListCall] = []
        var getEventCalls: [(calendarID: String, eventID: String)] = []
        var syncCalls: [SyncCall] = []
    }

    private let state: Mutex<State>

    public init(events: [CalendarEvent] = []) {
        var initial = State()
        for event in events {
            initial.revision += 1
            initial.events[event.id] = event
            initial.eventOrder.append(event.id)
            initial.changelog.append(RevisionEntry(revision: initial.revision, event: event))
        }
        self.state = Mutex(initial)
    }

    public var listCalls: [ListCall] { state.withLock { $0.listCalls } }
    public var getEventIDs: [String] { state.withLock { $0.getEventCalls.map(\.eventID) } }
    public var syncCalls: [SyncCall] { state.withLock { $0.syncCalls } }

    /// Inserts or updates an event, advancing the sync revision so incremental `syncEvents` polls see it.
    public func upsert(_ event: CalendarEvent) {
        state.withLock { s in
            s.revision += 1
            if s.events[event.id] == nil {
                s.eventOrder.append(event.id)
            }
            s.events[event.id] = event
            s.changelog.append(RevisionEntry(revision: s.revision, event: event))
        }
    }

    /// Marks an existing event as `"cancelled"`, advancing the sync revision so incremental polls see the cancellation.
    public func cancel(eventID: String) {
        state.withLock { s in
            guard var event = s.events[eventID] else { return }
            event.status = "cancelled"
            s.revision += 1
            s.events[eventID] = event
            s.changelog.append(RevisionEntry(revision: s.revision, event: event))
        }
    }

    /// Invalidates all previously issued sync tokens so the next `syncEvents` call simulates 410 Gone recovery.
    public func invalidateSyncTokens() {
        state.withLock { $0.validTokens.removeAll() }
    }

    public func listEvents(
        calendarID: String = "primary",
        timeMin: Date? = nil,
        timeMax: Date? = nil,
        query: String? = nil,
        maxResults: Int = 25
    ) async throws -> [CalendarEvent] {
        state.withLock { s in
            s.listCalls.append(
                ListCall(
                    calendarID: calendarID,
                    timeMin: timeMin,
                    timeMax: timeMax,
                    query: query,
                    maxResults: maxResults
                ))
            let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let ordered = s.eventOrder.compactMap { s.events[$0] }
            let filtered = ordered.filter { event in
                guard event.calendarID == calendarID, event.status != "cancelled" else { return false }
                if let timeMin, let eventEnd = Self.parseDate(event.end), eventEnd < timeMin {
                    return false
                }
                if let timeMax, let eventStart = Self.parseDate(event.start), eventStart > timeMax {
                    return false
                }
                if !trimmedQuery.isEmpty {
                    let haystack = "\(event.summary) \(event.description) \(event.location) \(event.organizer)"
                        .lowercased()
                    guard haystack.contains(trimmedQuery) else { return false }
                }
                return true
            }
            return Array(filtered.prefix(maxResults))
        }
    }

    public func getEvent(calendarID: String = "primary", eventID: String) async throws -> CalendarEvent {
        let found = state.withLock { s -> CalendarEvent? in
            s.getEventCalls.append((calendarID: calendarID, eventID: eventID))
            guard let event = s.events[eventID], event.calendarID == calendarID else { return nil }
            return event
        }
        guard let found else { throw CalendarError.eventNotFound(eventID) }
        return found
    }

    public func syncEvents(calendarID: String = "primary", syncToken: String?) async throws -> CalendarSyncPage {
        state.withLock { s in
            s.syncCalls.append(SyncCall(calendarID: calendarID, syncToken: syncToken))
            let nextToken = "fake-sync-\(s.revision)-\(s.syncCalls.count)"
            s.validTokens[nextToken] = s.revision

            if let syncToken, !syncToken.isEmpty, let sinceRevision = s.validTokens[syncToken] {
                var latestByID: [String: CalendarEvent] = [:]
                var order: [String] = []
                for entry in s.changelog where entry.revision > sinceRevision && entry.event.calendarID == calendarID {
                    if latestByID[entry.event.id] == nil {
                        order.append(entry.event.id)
                    }
                    latestByID[entry.event.id] = entry.event
                }
                let changed = order.compactMap { latestByID[$0] }
                return CalendarSyncPage(events: changed, nextSyncToken: nextToken, didFullSync: false)
            }

            // Full sync (either initial or recovered after invalidated token).
            let all = s.eventOrder.compactMap { s.events[$0] }.filter { $0.calendarID == calendarID }
            return CalendarSyncPage(events: all, nextSyncToken: nextToken, didFullSync: true)
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) { return date }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: value)
    }
}
