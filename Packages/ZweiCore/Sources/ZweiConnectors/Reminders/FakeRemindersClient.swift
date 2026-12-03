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
