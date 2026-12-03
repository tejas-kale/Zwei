import Foundation
import Synchronization

/// An in-memory fake ``RemindersClient`` for unit tests, engine tests and SwiftUI previews.
///
/// Holds lists and Reminders, answers reads as the EventKit adapter does (list selection, then
/// ``ReminderQuery/apply(to:)``), applies Writes to what it holds, and records every call.
public final class FakeRemindersClient: RemindersClient, Sendable {
    /// One call the fake answered, in order.
    public enum Call: Hashable, Sendable {
        case lists
        case reminders(ReminderQuery)
        case reminder(identifier: String)
        case ensureList(title: String)
        case createReminder(ReminderDraft)
        case deleteReminder(identifier: String)
        case completeReminder(identifier: String)
        case uncompleteReminder(identifier: String)
        case rescheduleReminder(identifier: String, dueDate: Date?, dueIncludesTime: Bool, alarms: [ReminderAlarm])
        case editReminder(identifier: String, title: String?, notes: String?)
        case fingerprint(identifier: String)
    }

    private struct State {
        var lists: [RemindersList]
        var reminders: [Reminder]
        var calls: [Call] = []
        var failure: RemindersError?
        var nextNumber = 1
    }

    private let state: Mutex<State>

    public init(lists: [RemindersList] = [], reminders: [Reminder] = []) {
        self.state = Mutex(State(lists: lists, reminders: reminders))
    }

    /// Every call so far, in order.
    public var calls: [Call] { state.withLock { $0.calls } }
    /// The queries of every `reminders(matching:)` call so far.
    public var queries: [ReminderQuery] {
        calls.compactMap { call -> ReminderQuery? in
            if case .reminders(let query) = call { return query }
            return nil
        }
    }
    public var allReminders: [Reminder] { state.withLock { $0.reminders } }
    public var allLists: [RemindersList] { state.withLock { $0.lists } }
    /// The drafts of every `createReminder` call so far, in order.
    public var createdDrafts: [ReminderDraft] {
        calls.compactMap { call -> ReminderDraft? in
            if case .createReminder(let draft) = call { return draft }
            return nil
        }
    }
    /// The identifiers of every `deleteReminder` call so far, in order.
    public var deletedIdentifiers: [String] {
        calls.compactMap { call -> String? in
            if case .deleteReminder(let identifier) = call { return identifier }
            return nil
        }
    }

    /// Every change call so far (complete, un-complete, reschedule, edit and delete), in order: the Writes the fake
    /// made to existing Reminders.
    public var changes: [Call] {
        calls.filter { call in
            switch call {
            case .completeReminder, .uncompleteReminder, .rescheduleReminder, .editReminder, .deleteReminder: true
            default: false
            }
        }
    }

    /// Inserts a Reminder, or replaces the one with the same identifier (as an edit in the Reminders app would).
    public func upsert(_ reminder: Reminder) {
        state.withLock { s in
            if let index = s.reminders.firstIndex(where: { $0.id == reminder.id }) {
                s.reminders[index] = reminder
            } else {
                s.reminders.append(reminder)
            }
        }
    }

    /// Adds a list, or replaces the one with the same id.
    public func upsert(_ list: RemindersList) {
        state.withLock { s in
            if let index = s.lists.firstIndex(where: { $0.id == list.id }) {
                s.lists[index] = list
            } else {
                s.lists.append(list)
            }
        }
    }

    /// Makes every later call throw `error` (for example ``RemindersError/accessDenied`` after a revoke); `nil` clears it.
    public func failAll(with error: RemindersError?) {
        state.withLock { $0.failure = error }
    }

    public func lists() async throws -> [RemindersList] {
        try state.withLock { s in
            s.calls.append(.lists)
            if let failure = s.failure { throw failure }
            return s.lists
        }
    }

    public func reminders(matching query: ReminderQuery) async throws -> [Reminder] {
        try state.withLock { s in
            s.calls.append(.reminders(query))
            if let failure = s.failure { throw failure }
            if let wanted = query.lists {
                for name in wanted where !s.lists.contains(where: { ReminderQuery(lists: [name]).includes($0) }) {
                    throw RemindersError.listNotFound(name)
                }
            }
            let listIDs = Set(s.lists.filter(query.includes).map(\.id))
            return query.apply(to: s.reminders.filter { listIDs.contains($0.listID) })
        }
    }

    public func reminder(identifier: String) async throws -> Reminder {
        try state.withLock { s in
            s.calls.append(.reminder(identifier: identifier))
            if let failure = s.failure { throw failure }
            guard let found = s.reminders.first(where: { $0.isIdentified(by: identifier) }) else {
                throw RemindersError.reminderNotFound(identifier)
            }
            return found
        }
    }

    public func ensureList(titled title: String) async throws -> RemindersList {
        try state.withLock { s in
            s.calls.append(.ensureList(title: title))
            if let failure = s.failure { throw failure }
            if let found = s.lists.first(where: {
                $0.allowsModifications && $0.title.caseInsensitiveCompare(title) == .orderedSame
            }) {
                return found
            }
            let made = RemindersList(id: "fake-list-\(s.nextNumber)", title: title, accountTitle: "iCloud")
            s.nextNumber += 1
            s.lists.append(made)
            return made
        }
    }

    public func createReminder(_ draft: ReminderDraft) async throws -> Reminder {
        try state.withLock { s in
            s.calls.append(.createReminder(draft))
            if let failure = s.failure { throw failure }
            guard let list = s.lists.first(where: { $0.id == draft.listID }) else {
                throw RemindersError.listNotFound(draft.listID)
            }
            guard list.allowsModifications else { throw RemindersError.listReadOnly(list.title) }
            let number = s.nextNumber
            s.nextNumber += 1
            let made = Reminder(
                externalIdentifier: "fake-ext-\(number)",
                localIdentifier: "fake-local-\(number)",
                title: draft.title,
                notes: draft.notes,
                url: draft.url,
                dueDate: draft.dueDate,
                dueIncludesTime: draft.dueIncludesTime,
                alarms: draft.alarms,
                recurrence: draft.recurrence,
                listID: list.id,
                listTitle: list.title,
                isCompleted: draft.completion != nil,
                completionDate: draft.completion.map { $0.date ?? Date() },
                lastModifiedDate: Date()
            )
            s.reminders.append(made)
            return made
        }
    }

    public func deleteReminder(identifier: String) async throws {
        try state.withLock { s in
            s.calls.append(.deleteReminder(identifier: identifier))
            if let failure = s.failure { throw failure }
            guard let index = s.reminders.firstIndex(where: { $0.isIdentified(by: identifier) }) else {
                throw RemindersError.reminderNotFound(identifier)
            }
            s.reminders.remove(at: index)
        }
    }

    public func completeReminder(identifier: String) async throws -> Reminder {
        try change(identifier, call: .completeReminder(identifier: identifier)) { reminder, now in
            reminder.isCompleted = true
            reminder.completionDate = now
        }
    }

    public func uncompleteReminder(identifier: String) async throws -> Reminder {
        try change(identifier, call: .uncompleteReminder(identifier: identifier)) { reminder, _ in
            reminder.isCompleted = false
            reminder.completionDate = nil
        }
    }

    public func rescheduleReminder(
        identifier: String, dueDate: Date?, dueIncludesTime: Bool, alarms: [ReminderAlarm]
    ) async throws -> Reminder {
        let call = Call.rescheduleReminder(
            identifier: identifier, dueDate: dueDate, dueIncludesTime: dueIncludesTime, alarms: alarms)
        return try change(identifier, call: call) { reminder, _ in
            reminder.dueDate = dueDate
            reminder.dueIncludesTime = dueIncludesTime
            reminder.alarms = alarms
        }
    }

    public func editReminder(identifier: String, title: String?, notes: String?) async throws -> Reminder {
        try change(identifier, call: .editReminder(identifier: identifier, title: title, notes: notes)) { reminder, _ in
            if let title { reminder.title = title }
            if let notes { reminder.notes = notes }
        }
    }

    /// Records `call`, then applies `apply` to the Reminder `identifier` names (in a list that allows changes), as
    /// EventKit would: a new last-modified date, and the Reminder as saved in return.
    private func change(
        _ identifier: String, call: Call, apply: (inout Reminder, Date) -> Void
    ) throws -> Reminder {
        try state.withLock { s in
            s.calls.append(call)
            if let failure = s.failure { throw failure }
            guard let index = s.reminders.firstIndex(where: { $0.isIdentified(by: identifier) }) else {
                throw RemindersError.reminderNotFound(identifier)
            }
            if let list = s.lists.first(where: { $0.id == s.reminders[index].listID }), !list.allowsModifications {
                throw RemindersError.listReadOnly(list.title)
            }
            let now = Date()
            apply(&s.reminders[index], now)
            // Strictly later than before, so a change always gives a new fingerprint and a new Item version.
            let previous = s.reminders[index].lastModifiedDate ?? .distantPast
            s.reminders[index].lastModifiedDate = max(now, previous.addingTimeInterval(1))
            return s.reminders[index]
        }
    }

    public func fingerprint(identifier: String) async throws -> String {
        try state.withLock { s in
            s.calls.append(.fingerprint(identifier: identifier))
            if let failure = s.failure { throw failure }
            guard let found = s.reminders.first(where: { $0.isIdentified(by: identifier) }) else {
                throw RemindersError.reminderNotFound(identifier)
            }
            return found.fingerprint
        }
    }
}
