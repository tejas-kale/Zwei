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
/// Reads span every list; Writes come through the Write tools' governance. Zwei asks for full Reminders access only
/// when you connect Reminders in Settings; until then, and after you disconnect, every call throws
/// ``RemindersError/notConnected``. Disconnecting cannot withdraw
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

    func ensureList(titled title: String) async throws -> RemindersList {
        let store = try connectedStore()
        if let found = store.calendars(for: .reminder).first(where: {
            $0.allowsContentModifications && $0.title.caseInsensitiveCompare(title) == .orderedSame
        }) {
            return Self.list(from: found)
        }
        let calendar = EKCalendar(for: .reminder, eventStore: store)
        calendar.title = title
        // The iCloud account where there is one, so the list syncs to the other device; else where new Reminders go.
        let iCloud = store.sources.first { $0.sourceType == .calDAV && $0.title.localizedCaseInsensitiveContains("icloud") }
        guard let source = iCloud ?? store.defaultCalendarForNewReminders()?.source else {
            throw RemindersError.listNotFound(title)
        }
        calendar.source = source
        try store.saveCalendar(calendar, commit: true)
        return Self.list(from: calendar)
    }

    func createReminder(_ draft: ReminderDraft) async throws -> Reminder {
        let store = try connectedStore()
        guard let calendar = store.calendar(withIdentifier: draft.listID) else {
            throw RemindersError.listNotFound(draft.listID)
        }
        guard calendar.allowsContentModifications else { throw RemindersError.listReadOnly(calendar.title) }
        let item = EKReminder(eventStore: store)
        item.calendar = calendar
        item.title = draft.title
        item.notes = draft.notes.isEmpty ? nil : draft.notes
        item.url = draft.url
        if let due = draft.dueDate {
            let units: Set<Calendar.Component> =
                draft.dueIncludesTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
            var components = Calendar.current.dateComponents(units, from: due)
            components.calendar = Calendar.current
            components.timeZone = draft.dueIncludesTime ? TimeZone.current : nil
            item.dueDateComponents = components
        }
        for alarm in draft.alarms {
            if let absolute = alarm.absoluteDate {
                item.addAlarm(EKAlarm(absoluteDate: absolute))
            } else if let offset = alarm.relativeOffset {
                item.addAlarm(EKAlarm(relativeOffset: offset))
            }
        }
        if let recurrence = draft.recurrence {
            item.addRecurrenceRule(Self.rule(from: recurrence))
        }
        if let completion = draft.completion {
            item.isCompleted = true
            if let date = completion.date { item.completionDate = date }
        }
        try store.save(item, commit: true)
        return Self.reminder(from: item)
    }

    func deleteReminder(identifier: String) async throws {
        let store = try connectedStore()
        try store.remove(try ekReminder(identifier: identifier, in: store), commit: true)
    }

    func completeReminder(identifier: String) async throws -> Reminder {
        try change(identifier) { item in item.isCompleted = true }
    }

    func uncompleteReminder(identifier: String) async throws -> Reminder {
        try change(identifier) { item in item.isCompleted = false }
    }

    func rescheduleReminder(
        identifier: String, dueDate: Date?, dueIncludesTime: Bool, alarms: [ReminderAlarm]
    ) async throws -> Reminder {
        try change(identifier) { item in
            // Only the due time and alarms change: the recurrence rule stays on the Reminder.
            item.dueDateComponents = dueDate.map { Self.dueComponents($0, includesTime: dueIncludesTime) }
            for alarm in item.alarms ?? [] { item.removeAlarm(alarm) }
            for alarm in alarms { item.addAlarm(Self.alarm(from: alarm)) }
        }
    }

    func editReminder(identifier: String, title: String?, notes: String?) async throws -> Reminder {
        try change(identifier) { item in
            if let title { item.title = title }
            if let notes { item.notes = notes.isEmpty ? nil : notes }
        }
    }

    func fingerprint(identifier: String) async throws -> String {
        try await reminder(identifier: identifier).fingerprint
    }

    /// Applies `apply` to the Reminder `identifier` names, in a list that allows changes, saves it and returns it.
    private func change(_ identifier: String, apply: (EKReminder) -> Void) throws -> Reminder {
        let store = try connectedStore()
        let item = try ekReminder(identifier: identifier, in: store)
        if let calendar = item.calendar, !calendar.allowsContentModifications {
            throw RemindersError.listReadOnly(calendar.title)
        }
        apply(item)
        try store.save(item, commit: true)
        return Self.reminder(from: item)
    }

    private static func dueComponents(_ due: Date, includesTime: Bool) -> DateComponents {
        let units: Set<Calendar.Component> =
            includesTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
        var components = Calendar.current.dateComponents(units, from: due)
        components.calendar = Calendar.current
        components.timeZone = includesTime ? TimeZone.current : nil
        return components
    }

    private static func alarm(from alarm: ReminderAlarm) -> EKAlarm {
        if let absolute = alarm.absoluteDate { return EKAlarm(absoluteDate: absolute) }
        return EKAlarm(relativeOffset: alarm.relativeOffset ?? 0)
    }

    private func ekReminder(identifier: String, in store: EKEventStore) throws -> EKReminder {
        if let local = store.calendarItem(withIdentifier: identifier) as? EKReminder { return local }
        if let external = store.calendarItems(withExternalIdentifier: identifier).lazy.compactMap({ $0 as? EKReminder }).first {
            return external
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

    /// Maps an `EKRecurrenceRule` field by field onto Zwei's plain value (``rule(from:)`` is the reverse).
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

    /// Maps Zwei's plain recurrence value field by field onto an `EKRecurrenceRule`.
    static func rule(from recurrence: ReminderRecurrence) -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency =
            switch recurrence.frequency {
            case .daily: .daily
            case .weekly: .weekly
            case .monthly: .monthly
            case .yearly: .yearly
            }
        // "The first Monday" is a week number on the day (EventKit takes one only in a monthly or yearly rule), or
        // a plain Monday with set position 1; both carry over as they are.
        let numbered = recurrence.frequency == .monthly || recurrence.frequency == .yearly
        let days = recurrence.daysOfTheWeek.compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = EKWeekday(rawValue: day.weekday) else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: numbered ? day.weekNumber : 0)
        }
        let end: EKRecurrenceEnd? =
            switch recurrence.end {
            case .date(let date): EKRecurrenceEnd(end: date)
            case .occurrenceCount(let count): EKRecurrenceEnd(occurrenceCount: count)
            case nil: nil
            }
        func numbers(_ values: [Int]) -> [NSNumber]? { values.isEmpty ? nil : values.map { NSNumber(value: $0) } }
        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: recurrence.interval,
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: numbers(recurrence.daysOfTheMonth),
            monthsOfTheYear: numbers(recurrence.monthsOfTheYear),
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: numbers(recurrence.setPositions),
            end: end
        )
    }
}
