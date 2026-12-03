import EventKit
import Foundation
#if os(iOS)
    import UIKit
#endif
import ZweiConnectors

/// Reminders access as Settings → Connectors shows it.
enum RemindersAccess: Equatable, Sendable {
    /// Never connected, or disconnected in Settings.
    case notConnected
    /// Connected in Settings with full Reminders access.
    case connected
    /// Full access was declined (or is restricted) and Reminders has not been connected.
    case denied
    /// Reminders was connected, but full access has since been withdrawn or reduced in System Settings.
    case revoked
}

/// The ``RemindersClient`` on EventKit. Lives in the app, not the package, so ZweiCore never imports EventKit.
///
/// Reads span every list. Zwei asks for full Reminders access only when you connect Reminders in Settings; until
/// then, and after you disconnect, every read throws ``RemindersError/notConnected``. Disconnecting cannot withdraw
/// the system permission (only System Settings can), so it is a local switch kept in UserDefaults on this device.
final class EventKitRemindersClient: RemindersClient, @unchecked Sendable {
    static let connectedKey = "remindersConnected"

    /// Where to fix Reminders access: Privacy → Reminders on the Mac, Zwei's own page of Settings on iPhone.
    @MainActor static var systemSettingsURL: URL {
        #if os(iOS)
            URL(string: UIApplication.openSettingsURLString)!
        #else
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")!
        #endif
    }

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var storage: EKEventStore?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Made on first use, so building the client never touches EventKit.
    private var store: EKEventStore {
        lock.withLock {
            if let storage { return storage }
            let made = EKEventStore()
            storage = made
            return made
        }
    }

    private var isConnectedInSettings: Bool { defaults.bool(forKey: Self.connectedKey) }

    /// The access Settings shows, from the system's authorisation and whether Reminders is connected here.
    var access: RemindersAccess {
        let connected = isConnectedInSettings
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return connected ? .connected : .notConnected
        case .notDetermined: return .notConnected
        case .denied, .restricted, .writeOnly: return connected ? .revoked : .denied
        @unknown default: return connected ? .revoked : .denied
        }
    }

    /// Asks for full Reminders access (the system prompts only the first time) and connects Reminders if granted.
    func connect() async throws -> RemindersAccess {
        let granted = try await store.requestFullAccessToReminders()
        defaults.set(granted, forKey: Self.connectedKey)
        return access
    }

    /// Stops Zwei reading Reminders on this device. The system permission stays as it is.
    func disconnect() {
        defaults.set(false, forKey: Self.connectedKey)
    }

    // MARK: RemindersClient

    func lists() async throws -> [RemindersList] {
        let store = try connectedStore()
        return store.calendars(for: .reminder).map(Self.list(from:))
    }

    func reminders(matching query: ReminderQuery) async throws -> [Reminder] {
        let store = try connectedStore()
        let all = store.calendars(for: .reminder)
        if let wanted = query.lists {
            for name in wanted where !all.contains(where: { ReminderQuery(lists: [name]).includes(Self.list(from: $0)) }) {
                throw RemindersError.listNotFound(name)
            }
        }
        let calendars = all.filter { query.includes(Self.list(from: $0)) }
        guard !calendars.isEmpty else { return [] }
        // Fetch by completion only, then let the query filter the due window, so undated and boundary Reminders are
        // treated exactly as the fake treats them.
        let predicate: NSPredicate =
            switch query.completion {
            case .incomplete:
                store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
            case .completed:
                store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: calendars)
            case .any:
                store.predicateForReminders(in: calendars)
            }
        let fetched = await withCheckedContinuation { (continuation: CheckedContinuation<[Reminder], Never>) in
            _ = store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: (reminders ?? []).map(Self.reminder(from:)))
            }
        }
        return query.apply(to: fetched)
    }

    func reminder(identifier: String) async throws -> Reminder {
        let store = try connectedStore()
        if let local = store.calendarItem(withIdentifier: identifier) as? EKReminder {
            return Self.reminder(from: local)
        }
        if let external = store.calendarItems(withExternalIdentifier: identifier).lazy.compactMap({ $0 as? EKReminder }).first {
            return Self.reminder(from: external)
        }
        throw RemindersError.reminderNotFound(identifier)
    }

    private func connectedStore() throws -> EKEventStore {
        switch access {
        case .connected: return store
        case .notConnected: throw RemindersError.notConnected
        case .denied, .revoked: throw RemindersError.accessDenied
        }
    }

    // MARK: Mapping

    private static func list(from calendar: EKCalendar) -> RemindersList {
        RemindersList(
            id: calendar.calendarIdentifier,
            title: calendar.title,
            accountTitle: calendar.source?.title ?? "",
            allowsModifications: calendar.allowsContentModifications
        )
    }

    static func reminder(from item: EKReminder) -> Reminder {
        let components = item.dueDateComponents
        let dueDate = components.flatMap { ($0.calendar ?? Calendar.current).date(from: $0) }
        return Reminder(
            externalIdentifier: item.calendarItemExternalIdentifier ?? "",
            localIdentifier: item.calendarItemIdentifier,
            title: item.title ?? "",
            notes: item.notes ?? "",
            url: item.url,
            dueDate: dueDate,
            dueIncludesTime: components?.hour != nil,
            alarms: (item.alarms ?? []).map { alarm in
                if let absolute = alarm.absoluteDate { return ReminderAlarm(absoluteDate: absolute) }
                return ReminderAlarm(relativeOffset: alarm.relativeOffset)
            },
            recurrence: item.recurrenceRules?.first.map(recurrence(from:)),
            listID: item.calendar?.calendarIdentifier ?? "",
            listTitle: item.calendar?.title ?? "",
            isCompleted: item.isCompleted,
            completionDate: item.completionDate,
            lastModifiedDate: item.lastModifiedDate
        )
    }

    /// Maps an `EKRecurrenceRule` field by field onto Zwei's plain value. (The reverse comes with Reminders Writes.)
    static func recurrence(from rule: EKRecurrenceRule) -> ReminderRecurrence {
        let frequency: ReminderRecurrence.Frequency
        switch rule.frequency {
        case .daily: frequency = .daily
        case .weekly: frequency = .weekly
        case .monthly: frequency = .monthly
        case .yearly: frequency = .yearly
        @unknown default: frequency = .daily
        }
        var end: ReminderRecurrence.End?
        if let recurrenceEnd = rule.recurrenceEnd {
            if let endDate = recurrenceEnd.endDate {
                end = .date(endDate)
            } else {
                end = .occurrenceCount(recurrenceEnd.occurrenceCount)
            }
        }
        return ReminderRecurrence(
            frequency: frequency,
            interval: rule.interval,
            daysOfTheWeek: (rule.daysOfTheWeek ?? []).map {
                ReminderRecurrence.DayOfWeek(weekday: $0.dayOfTheWeek.rawValue, weekNumber: $0.weekNumber)
            },
            daysOfTheMonth: (rule.daysOfTheMonth ?? []).map(\.intValue),
            monthsOfTheYear: (rule.monthsOfTheYear ?? []).map(\.intValue),
            setPositions: (rule.setPositions ?? []).map(\.intValue),
            end: end
        )
    }
}
