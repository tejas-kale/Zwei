import CryptoKit
import Foundation

/// One Apple Reminders list (an EventKit calendar of reminders), in any account.
public struct RemindersList: Hashable, Codable, Sendable, Identifiable {
    /// EventKit's `calendarIdentifier`: stable on this device, not across devices.
    public let id: String
    public var title: String
    /// The account the list belongs to (for example "iCloud"), or empty if unknown.
    public var accountTitle: String
    /// Whether Zwei may add or change Reminders in this list.
    public var allowsModifications: Bool

    public init(id: String, title: String, accountTitle: String = "", allowsModifications: Bool = true) {
        self.id = id
        self.title = title
        self.accountTitle = accountTitle
        self.allowsModifications = allowsModifications
    }
}

/// An alarm on a Reminder: at an absolute time, or at an offset from its due time.
public struct ReminderAlarm: Hashable, Codable, Sendable {
    public var absoluteDate: Date?
    /// Seconds from the due time (negative is before), when the alarm is not absolute.
    public var relativeOffset: TimeInterval?

    public init(absoluteDate: Date? = nil, relativeOffset: TimeInterval? = nil) {
        self.absoluteDate = absoluteDate
        self.relativeOffset = relativeOffset
    }

    /// An alarm at `date`.
    public static func at(_ date: Date) -> ReminderAlarm { ReminderAlarm(absoluteDate: date) }
}

/// A Reminder's recurrence rule as a plain value. The app's EventKit adapter maps it to and from `EKRecurrenceRule`
/// field by field, so the package never sees EventKit.
public struct ReminderRecurrence: Hashable, Codable, Sendable {
    public enum Frequency: String, Hashable, Codable, Sendable {
        case daily, weekly, monthly, yearly
    }

    /// A day of the week, optionally the nth of the month or year (as `EKRecurrenceDayOfWeek`).
    public struct DayOfWeek: Hashable, Codable, Sendable {
        /// 1 = Sunday … 7 = Saturday, as `EKWeekday`.
        public var weekday: Int
        /// 0 for every such day; 1…5 or -1…-5 for the nth (or nth from last) in the month or year.
        public var weekNumber: Int

        public init(weekday: Int, weekNumber: Int = 0) {
            self.weekday = weekday
            self.weekNumber = weekNumber
        }
    }

    /// When the recurrence stops, if ever.
    public enum End: Hashable, Codable, Sendable {
        case date(Date)
        case occurrenceCount(Int)
    }

    public var frequency: Frequency
    /// Every `interval` days, weeks, months or years; at least 1.
    public var interval: Int
    public var daysOfTheWeek: [DayOfWeek]
    /// 1…31, or -1…-31 counting from the end of the month.
    public var daysOfTheMonth: [Int]
    /// 1…12.
    public var monthsOfTheYear: [Int]
    /// Which of the matching occurrences in each period to keep (for example -1 for the last).
    public var setPositions: [Int]
    public var end: End?

    public init(
        frequency: Frequency,
        interval: Int = 1,
        daysOfTheWeek: [DayOfWeek] = [],
        daysOfTheMonth: [Int] = [],
        monthsOfTheYear: [Int] = [],
        setPositions: [Int] = [],
        end: End? = nil
    ) {
        self.frequency = frequency
        self.interval = max(1, interval)
        self.daysOfTheWeek = daysOfTheWeek
        self.daysOfTheMonth = daysOfTheMonth
        self.monthsOfTheYear = monthsOfTheYear
        self.setPositions = setPositions
        self.end = end
    }

    /// A short English description, such as "Every 2 weeks on Mon, Thu" or "Every month on the first Mon".
    public var summary: String {
        let unit: String =
            switch frequency {
            case .daily: "day"
            case .weekly: "week"
            case .monthly: "month"
            case .yearly: "year"
            }
        var text = interval == 1 ? "Every \(unit)" : "Every \(interval) \(unit)s"
        if !monthsOfTheYear.isEmpty {
            text += " in " + monthsOfTheYear.map(Self.monthName).joined(separator: ", ")
        }
        if !daysOfTheWeek.isEmpty {
            text += " on " + daysOfTheWeek.map(Self.describe).joined(separator: ", ")
        }
        if !daysOfTheMonth.isEmpty {
            text += " on day " + daysOfTheMonth.map(String.init).joined(separator: ", ")
        }
        if !setPositions.isEmpty {
            text += " (occurrence " + setPositions.map(String.init).joined(separator: ", ") + ")"
        }
        switch end {
        case .date(let date):
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            text += ", until \(formatter.string(from: date))"
        case .occurrenceCount(let count):
            text += ", \(count) times"
        case nil:
            break
        }
        return text
    }

    private static let weekdayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let monthNames = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    private static func monthName(_ month: Int) -> String {
        (1...12).contains(month) ? monthNames[month - 1] : String(month)
    }

    private static func describe(_ day: DayOfWeek) -> String {
        let name = (1...7).contains(day.weekday) ? weekdayNames[day.weekday - 1] : "day \(day.weekday)"
        switch day.weekNumber {
        case 0: return name
        case 1: return "the first \(name)"
        case 2: return "the second \(name)"
        case 3: return "the third \(name)"
        case 4: return "the fourth \(name)"
        case 5: return "the fifth \(name)"
        case -1: return "the last \(name)"
        default: return "\(name) (week \(day.weekNumber))"
        }
    }
}

/// One Reminder in Apple Reminders, as Zwei sees it through EventKit.
public struct Reminder: Hashable, Codable, Sendable, Identifiable {
    /// EventKit's `calendarItemExternalIdentifier`, meant to be stable across devices. The Item's service reference.
    public var externalIdentifier: String
    /// EventKit's `calendarItemIdentifier`, a hint that is only good on this device.
    public var localIdentifier: String
    public var title: String
    public var notes: String
    public var url: URL?
    /// When it is due. For a date-only Reminder, the start of that day in the device's time zone.
    public var dueDate: Date?
    /// Whether ``dueDate`` carries a time of day; false for a Reminder due on a date only.
    public var dueIncludesTime: Bool
    public var alarms: [ReminderAlarm]
    public var recurrence: ReminderRecurrence?
    /// The ``RemindersList/id`` of its list.
    public var listID: String
    public var listTitle: String
    public var isCompleted: Bool
    public var completionDate: Date?
    /// EventKit's `lastModifiedDate`. Each new value Zwei reads is a new Item version.
    public var lastModifiedDate: Date?

    /// The external identifier, or the local one if EventKit gave no external identifier.
    public var id: String { externalIdentifier.isEmpty ? localIdentifier : externalIdentifier }

    public init(
        externalIdentifier: String,
        localIdentifier: String = "",
        title: String,
        notes: String = "",
        url: URL? = nil,
        dueDate: Date? = nil,
        dueIncludesTime: Bool = true,
        alarms: [ReminderAlarm] = [],
        recurrence: ReminderRecurrence? = nil,
        listID: String,
        listTitle: String,
        isCompleted: Bool = false,
        completionDate: Date? = nil,
        lastModifiedDate: Date? = nil
    ) {
        self.externalIdentifier = externalIdentifier
        self.localIdentifier = localIdentifier
        self.title = title
        self.notes = notes
        self.url = url
        self.dueDate = dueDate
        self.dueIncludesTime = dueIncludesTime
        self.alarms = alarms
        self.recurrence = recurrence
        self.listID = listID
        self.listTitle = listTitle
        self.isCompleted = isCompleted
        self.completionDate = completionDate
        self.lastModifiedDate = lastModifiedDate
    }

    /// Whether `identifier` names this Reminder, by its external or local identifier.
    public func isIdentified(by identifier: String) -> Bool {
        !identifier.isEmpty && (identifier == externalIdentifier || identifier == localIdentifier)
    }

    /// The state a Proposal holds for Confirm to compare. EventKit's local identifiers can differ between devices,
    /// and rapid edits can share a modification timestamp, so compare the Reminder's contents as well.
    public var fingerprint: String {
        var state = self
        state.externalIdentifier = id
        state.localIdentifier = ""
        state.listID = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        // Reminder contains only Codable value types. Non-finite numeric values are encoded as strings.
        let data = try! encoder.encode(state)
        return "reminder-v2:" + Data(SHA256.hash(data: data)).base64EncodedString()
    }
}

/// What a create Write asks Apple Reminders to make.
public struct ReminderDraft: Hashable, Codable, Sendable {
    /// The completion state to restore when recreating a completed Reminder.
    public struct Completion: Hashable, Codable, Sendable {
        public let date: Date?

        public init(date: Date?) {
            self.date = date
        }
    }

    public var title: String
    public var notes: String
    public var url: URL?
    public var dueDate: Date?
    /// Whether ``dueDate`` carries a time of day. Zwei's own creates always do (the default nudge time at least).
    public var dueIncludesTime: Bool
    public var alarms: [ReminderAlarm]
    public var recurrence: ReminderRecurrence?
    public var completion: Completion?
    /// The ``RemindersList/id`` of the list to create it in.
    public var listID: String

    public init(
        title: String,
        notes: String = "",
        url: URL? = nil,
        dueDate: Date? = nil,
        dueIncludesTime: Bool = true,
        alarms: [ReminderAlarm] = [],
        recurrence: ReminderRecurrence? = nil,
        completion: Completion? = nil,
        listID: String
    ) {
        self.title = title
        self.notes = notes
        self.url = url
        self.dueDate = dueDate
        self.dueIncludesTime = dueIncludesTime
        self.alarms = alarms
        self.recurrence = recurrence
        self.completion = completion
        self.listID = listID
    }

    /// A draft that makes `reminder` again with the same contents (title, notes, link, due time, alarms and
    /// recurrence and completion state) in the list `listID`: how the Undo of a delete brings a Reminder back, as a new Reminder.
    public init(recreating reminder: Reminder, listID: String) {
        self.init(
            title: reminder.title,
            notes: reminder.notes,
            url: reminder.url,
            dueDate: reminder.dueDate,
            dueIncludesTime: reminder.dueIncludesTime,
            alarms: reminder.alarms,
            recurrence: reminder.recurrence,
            completion: reminder.isCompleted ? Completion(date: reminder.completionDate) : nil,
            listID: listID
        )
    }
}

/// The Reminders connector's settings that Reminders Writes need, as Settings → Connectors → Reminders holds them.
public struct RemindersWriteSettings: Hashable, Sendable {
    /// The Zwei list's name when none has been chosen, and the list Connect creates if it is missing.
    public static let defaultListTitle = "Zwei"

    /// The chosen Zwei list's ``RemindersList/id`` on this device, if any.
    public var zweiListID: String?
    /// The Zwei list's name: found (or created) by name when ``zweiListID`` is unset or unknown on this device.
    public var zweiListTitle: String
    /// The default nudge time: the time of day given to a Reminder whose message names a date but no time.
    public var nudgeHour: Int
    public var nudgeMinute: Int
    /// The time zone dates in messages are read in.
    public var timeZone: TimeZone

    public init(
        zweiListID: String? = nil,
        zweiListTitle: String = RemindersWriteSettings.defaultListTitle,
        nudgeHour: Int = 9,
        nudgeMinute: Int = 0,
        timeZone: TimeZone = .current
    ) {
        self.zweiListID = zweiListID
        self.zweiListTitle = zweiListTitle
        self.nudgeHour = min(23, max(0, nudgeHour))
        self.nudgeMinute = min(59, max(0, nudgeMinute))
        self.timeZone = timeZone
    }

    /// The default nudge time as "HH:mm".
    public var nudgeTimeText: String { String(format: "%02d:%02d", nudgeHour, nudgeMinute) }
}

/// Which Reminders a read wants by completion state.
public enum ReminderCompletionFilter: String, Hashable, Codable, Sendable, CaseIterable {
    case incomplete, completed, any
}

/// What to read from Apple Reminders: which lists, which completion state, and a due window.
///
/// The fake and the EventKit adapter both finish a read with ``apply(to:)``, so they filter, order and cap alike.
public struct ReminderQuery: Hashable, Codable, Sendable {
    /// Lists to read, each matched by ``RemindersList/id`` or, ignoring case, by title. `nil` reads every list.
    public var lists: [String]?
    public var completion: ReminderCompletionFilter
    /// Earliest due time, inclusive. Setting either bound leaves out Reminders with no due date.
    public var dueStart: Date?
    /// Latest due time, inclusive.
    public var dueEnd: Date?
    public var limit: Int

    public init(
        lists: [String]? = nil,
        completion: ReminderCompletionFilter = .incomplete,
        dueStart: Date? = nil,
        dueEnd: Date? = nil,
        limit: Int = 50
    ) {
        self.lists = lists
        self.completion = completion
        self.dueStart = dueStart
        self.dueEnd = dueEnd
        self.limit = limit
    }

    /// Whether `list` is one this query reads.
    public func includes(_ list: RemindersList) -> Bool {
        guard let lists else { return true }
        return lists.contains { wanted in
            wanted == list.id || wanted.caseInsensitiveCompare(list.title) == .orderedSame
        }
    }

    /// Whether `reminder` matches, apart from its list.
    public func matches(_ reminder: Reminder) -> Bool {
        switch completion {
        case .incomplete: if reminder.isCompleted { return false }
        case .completed: if !reminder.isCompleted { return false }
        case .any: break
        }
        if dueStart != nil || dueEnd != nil {
            guard let due = reminder.dueDate else { return false }
            if let dueStart, due < dueStart { return false }
            if let dueEnd, due > dueEnd { return false }
        }
        return true
    }

    /// Filters `reminders` by completion and due window, orders them by due time (undated last, then by title) and
    /// keeps the first ``limit``. List selection is the caller's.
    public func apply(to reminders: [Reminder]) -> [Reminder] {
        let matching = reminders.filter(matches)
        let ordered = matching.enumerated().sorted { lhs, rhs in
            switch (lhs.element.dueDate, rhs.element.dueDate) {
            case (let l?, let r?) where l != r: return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            default:
                let byTitle = lhs.element.title.localizedCaseInsensitiveCompare(rhs.element.title)
                if byTitle != .orderedSame { return byTitle == .orderedAscending }
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
        return Array(ordered.prefix(max(0, limit)))
    }
}

/// Errors from Apple Reminders reads and Writes. Never include Reminder content.
public enum RemindersError: Error, Hashable, Sendable, LocalizedError {
    /// The Reminders connector is off in Settings.
    case notConnected
    /// Zwei does not have full Reminders access (declined, revoked or restricted).
    case accessDenied
    case listNotFound(String)
    case reminderNotFound(String)
    /// The list does not allow changes (for example a shared list Zwei may only read).
    case listReadOnly(String)
    /// A Write's arguments were missing or malformed (for example a due date that is not a date).
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "Reminders is not connected. Connect it in Settings → Connectors."
        case .accessDenied:
            "Zwei does not have full access to Reminders. Allow it in System Settings → Privacy & Security → Reminders."
        case .listNotFound(let name):
            "Reminders list not found: \(name)"
        case .reminderNotFound(let id):
            "Reminder not found: \(id)"
        case .listReadOnly(let name):
            "The Reminders list '\(name)' cannot be changed."
        case .invalidArguments(let detail):
            "Invalid Reminder: \(detail)"
        }
    }
}

/// Access to Apple Reminders. The app implements it on EventKit; ``FakeRemindersClient`` stands in for tests.
///
/// Every read spans all lists unless the query names some. Writes go through ``WriteToolRegistry``, so they are
/// governed like every other Write. Each change returns the Reminder as saved, so its Undo can be built from it.
public protocol RemindersClient: Sendable {
    /// Every Reminders list in every account.
    func lists() async throws -> [RemindersList]
    /// Reminders matching `query`, ordered as ``ReminderQuery/apply(to:)`` orders them.
    func reminders(matching query: ReminderQuery) async throws -> [Reminder]
    /// One Reminder by its external or local identifier.
    func reminder(identifier: String) async throws -> Reminder

    /// The list called `title` (ignoring case) that Zwei may change, created in the iCloud account if there is none.
    func ensureList(titled title: String) async throws -> RemindersList
    /// Creates a Reminder and returns it as saved, with its identifiers.
    func createReminder(_ draft: ReminderDraft) async throws -> Reminder
    /// Deletes a Reminder by its external or local identifier.
    func deleteReminder(identifier: String) async throws
    /// Marks a Reminder completed (now) and returns it as saved.
    func completeReminder(identifier: String) async throws -> Reminder
    /// Marks a Reminder not completed and returns it as saved.
    func uncompleteReminder(identifier: String) async throws -> Reminder
    /// Sets a Reminder's due time (`nil` for none) and its alarms, keeping everything else (its recurrence included),
    /// and returns it as saved.
    func rescheduleReminder(
        identifier: String, dueDate: Date?, dueIncludesTime: Bool, alarms: [ReminderAlarm]
    ) async throws -> Reminder
    /// Changes a Reminder's title and notes (`nil` keeps one as it is) and returns it as saved.
    func editReminder(identifier: String, title: String?, notes: String?) async throws -> Reminder
    /// The Reminder's current ``Reminder/fingerprint``, for Confirm to see whether it changed since its Proposal.
    func fingerprint(identifier: String) async throws -> String
}
