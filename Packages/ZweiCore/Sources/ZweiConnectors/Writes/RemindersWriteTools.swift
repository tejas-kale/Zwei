import Foundation
import ZweiDomain

/// Reminders Writes on ``WriteToolRegistry``: the `reminders_create` tool and the Undo that deletes what it created.
///
/// Permission goes through the usual ``WriteToolSpec`` contract. The tool's arguments quote the words of the message
/// that give the date and the time, and those words are the create's material fields, so the existing check decides:
/// a message with a date (and a time, or none, for the default nudge time) runs at once; a message with no date, or
/// a time the message did not give, leaves a material field unmatched and the create becomes a Proposal holding
/// Zwei's suggested date.
extension WriteToolRegistry {
    static let remindersToolPrefix = "reminders_"
    static let remindersCreateToolName = "reminders_create"
    /// Deletes a Reminder by its identifier: the Undo of a create. #79 also offers it as a Write tool of its own.
    static let remindersDeleteToolName = "reminders_delete"

    /// Material-field stand-ins that no message contains, so a date Zwei suggested, or a time the message did not
    /// give, always needs a Proposal.
    static let suggestedDateMarker = "(date suggested by Zwei)"
    static let unstatedTimeMarker = "(time not given in the message)"

    func remindersWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        let settings = remindersSettings
        return [
            makeTool(
                name: Self.remindersCreateToolName,
                description:
                    "Set a Reminder in Apple Reminders, with an alarm at its due time (Write). Call it once per Reminder: several Reminders in one message are several calls. It goes in the Zwei list unless the message names another list. If the message gives a date but no time, pass due_time '' and the user's default nudge time is used. If the message gives no date, still call it with your suggested date and date_words '': it becomes a Proposal for the user to Confirm.",
                parameters: [
                    "title": "What to be reminded of, in the user's own words from the message (e.g. 'call Anna')",
                    "due_date": "Due date as YYYY-MM-DD: the message's date, or your suggested date if it gives none",
                    "due_time": "Due time as HH:mm (24-hour) if the message states one, or '' for the default nudge time",
                    "date_words":
                        "The exact words of the message that give the date (e.g. 'on Friday', 'tomorrow'), or '' if it gives none",
                    "time_words":
                        "The exact words of the message that give the time (e.g. 'at 9', '4pm'), or '' if it gives none",
                    "list": "The Reminders list the message names (e.g. 'Shopping'), or '' for the Zwei list",
                    "notes": "One line of context for the Reminder's notes, or ''",
                    "url": "A link to where this came from (an email, PR or event), or ''",
                ],
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersCreate,
                    actionVerbs: [
                        "remind me", "remind", "set a reminder", "add a reminder", "create a reminder",
                        "make a reminder", "set reminders", "add reminders",
                    ],
                    requiresExplicitContent: false
                ) { args in
                    Self.reminderCreatePreview(args, settings: settings(), now: now())
                },
                now: now
            )
        ]
    }

    /// What a `reminders_create` call will do, and what the message must contain for it to run at once.
    static func reminderCreatePreview(
        _ arguments: [String: String],
        settings: RemindersWriteSettings,
        now: Date
    ) -> WriteOperationPreview {
        let request = ReminderCreateRequest(arguments: arguments, settings: settings)
        let dueText = request.due.map { reminderDueText($0, now: now, timeZone: settings.timeZone) } ?? "(no date)"
        let listTitle = request.listName ?? settings.zweiListTitle
        var details = [
            ItemDetail(label: "Title", value: request.title),
            ItemDetail(label: "Due", value: dueText),
            ItemDetail(label: "List", value: listTitle),
        ]
        if request.dateWords.isEmpty {
            details.append(ItemDetail(label: "Date", value: "Suggested by Zwei"))
        } else if request.usesDefaultTime {
            details.append(ItemDetail(label: "Time", value: "Default nudge time"))
        }
        if !request.notes.isEmpty {
            details.append(ItemDetail(label: "Notes", value: request.notes))
        }

        var material = [request.dateWords.isEmpty ? suggestedDateMarker : request.dateWords]
        if !request.usesDefaultTime {
            material.append(request.timeWords.isEmpty ? unstatedTimeMarker : request.timeWords)
        }
        if let listName = request.listName {
            material.append(listName)
        }
        let listSuffix = request.listName.map { ", in \($0)" } ?? ""
        return WriteOperationPreview(
            summary: "Set Reminder: \(request.title), \(dueText)\(listSuffix)",
            details: details,
            materialFields: material,
            targetHints: [request.title]
        )
    }

    /// Runs a Reminders Write (or the Undo of one) by tool name.
    func performReminders(
        toolName: String,
        arguments: [String: String],
        writeID: UUID,
        now: Date,
        expiresAt: Date,
        allowUndoGeneration: Bool
    ) async throws -> WriteExecutionResult {
        guard let reminders else { throw RemindersError.notConnected }
        switch toolName {
        case Self.remindersCreateToolName:
            let settings = remindersSettings()
            let request = ReminderCreateRequest(arguments: arguments, settings: settings)
            guard !request.title.isEmpty else { throw RemindersError.invalidArguments("title is required") }
            guard let due = request.due else {
                throw RemindersError.invalidArguments(request.dueProblem ?? "due_date is required")
            }
            let list = try await reminderList(named: request.listName, settings: settings, client: reminders)
            guard list.allowsModifications else { throw RemindersError.listReadOnly(list.title) }
            let created = try await reminders.createReminder(
                ReminderDraft(
                    title: request.title,
                    notes: request.noteText,
                    url: request.url,
                    dueDate: due,
                    dueIncludesTime: true,
                    alarms: [.at(due)],
                    listID: list.id
                ))
            let dueText = Self.reminderDueText(due, now: now, timeZone: settings.timeZone)
            let listSuffix = request.listName == nil ? "" : ", in \(list.title)"
            let undo: WriteUndoRecord? =
                allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: Self.remindersDeleteToolName,
                    undoArguments: ["reminder_id": created.id],
                    summary: "Remove Reminder '\(request.title)'",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID,
                summary: "Reminder set: \(request.title), \(dueText)\(listSuffix)",
                url: nil,
                succeeded: true,
                undo: undo
            )

        case Self.remindersDeleteToolName:
            let identifier = required(arguments, "reminder_id")
            try await reminders.deleteReminder(identifier: identifier)
            // Undo of a delete (recreating the Reminder from the Item Zwei holds) arrives with #79.
            return WriteExecutionResult(id: writeID, summary: "Deleted Reminder", url: nil, succeeded: true, undo: nil)

        default:
            throw NSError(
                domain: "ZweiConnectors.WriteToolRegistry",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown Write tool: \(toolName)"]
            )
        }
    }

    /// The list a create goes to: the one the message names, else the Zwei list (by id, then by name, created if
    /// missing).
    private func reminderList(
        named name: String?,
        settings: RemindersWriteSettings,
        client: any RemindersClient
    ) async throws -> RemindersList {
        if let name {
            let lists = try await client.lists()
            let matching = lists.filter { ReminderQuery(lists: [name]).includes($0) }
            guard let found = matching.first(where: \.allowsModifications) ?? matching.first else {
                throw RemindersError.listNotFound(name)
            }
            return found
        }
        if let id = settings.zweiListID, !id.isEmpty, let found = try await client.lists().first(where: { $0.id == id }) {
            return found
        }
        return try await client.ensureList(titled: settings.zweiListTitle)
    }

    /// A due time as the result entry shows it: "Fri 09:00" within the coming week, "Fri 18 Dec 09:00" beyond.
    static func reminderDueText(_ due: Date, now: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        let withinWeek = due >= now.addingTimeInterval(-24 * 60 * 60) && due < now.addingTimeInterval(6 * 24 * 60 * 60)
        formatter.dateFormat = withinWeek ? "EEE HH:mm" : "EEE d MMM HH:mm"
        return formatter.string(from: due)
    }
}

/// The arguments of a `reminders_create` call, read against the Reminders settings.
struct ReminderCreateRequest {
    var title: String
    /// The due time: the message's date at its time, or at the default nudge time when it gives none.
    var due: Date?
    /// Why ``due`` is missing, if it is.
    var dueProblem: String?
    var usesDefaultTime: Bool
    var dateWords: String
    var timeWords: String
    /// The list the message names; `nil` for the Zwei list.
    var listName: String?
    var notes: String
    var url: URL?

    init(arguments: [String: String], settings: RemindersWriteSettings) {
        func value(_ key: String) -> String {
            (arguments[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        title = value("title")
        dateWords = value("date_words")
        timeWords = value("time_words")
        let list = value("list")
        listName = list.isEmpty ? nil : list
        notes = value("notes")
        let rawURL = value("url")
        url = rawURL.isEmpty ? nil : URL(string: rawURL)

        let rawDate = value("due_date")
        let rawTime = value("due_time")
        usesDefaultTime = rawTime.isEmpty
        due = nil
        dueProblem = nil

        let dateParts = rawDate.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard dateParts.count == 3 else {
            dueProblem =
                rawDate.isEmpty
                ? "due_date is required (pass your suggested date if the message gives none)"
                : "due_date '\(rawDate)' is not YYYY-MM-DD"
            return
        }
        var hour = settings.nudgeHour
        var minute = settings.nudgeMinute
        if !rawTime.isEmpty {
            let timeParts = rawTime.split(separator: ":").compactMap { Int($0) }
            guard timeParts.count >= 2, (0...23).contains(timeParts[0]), (0...59).contains(timeParts[1]) else {
                dueProblem = "due_time '\(rawTime)' is not HH:mm"
                return
            }
            hour = timeParts[0]
            minute = timeParts[1]
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = settings.timeZone
        due = calendar.date(
            from: DateComponents(year: dateParts[0], month: dateParts[1], day: dateParts[2], hour: hour, minute: minute))
        if due == nil { dueProblem = "due_date '\(rawDate)' is not a date" }
    }

    /// The Reminder's notes: the link back first (the Reminders app may not show the URL field), then the context.
    var noteText: String {
        [url?.absoluteString, notes.isEmpty ? nil : notes].compactMap { $0 }.joined(separator: "\n")
    }
}
