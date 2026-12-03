import Foundation
import ZweiDomain

/// Reminders Writes on ``WriteToolRegistry``: create, complete, un-complete, reschedule, edit and delete, each with
/// its Undo.
///
/// Permission goes through the usual ``WriteToolSpec`` contract. A create's (and a reschedule's) arguments quote the
/// words of the message that give the date and the time, and those words are its material fields, so the existing
/// check decides: a message with a date (and a time, or none, for the default nudge time) runs at once; a message
/// with no date, or a time the message did not give, leaves a material field unmatched and the Write becomes a
/// Proposal holding Zwei's suggested date.
///
/// A change to an existing Reminder targets the Reminder read in the same Turn, under ``WriteTargetNaming``: the
/// message must point at it more clearly than at any other Reminder read, and a Reminder outside the Zwei list must be
/// named by its whole title or its list. Otherwise the change becomes a Proposal naming the Reminder Zwei means, and
/// Confirm re-reads it (its fingerprint) first.
extension WriteToolRegistry {
    static let remindersToolPrefix = "reminders_"
    static let remindersCreateToolName = "reminders_create"
    static let remindersCompleteToolName = "reminders_complete"
    static let remindersUncompleteToolName = "reminders_uncomplete"
    static let remindersRescheduleToolName = "reminders_reschedule"
    static let remindersEditToolName = "reminders_edit"
    /// Deletes a Reminder: a Write tool of its own, and the Undo of a create.
    static let remindersDeleteToolName = "reminders_delete"
    /// Undo only, never offered to the model: puts back a Reminder's earlier due time and alarms.
    static let remindersRestoreScheduleToolName = "reminders_restore_schedule"
    /// Undo only, never offered to the model: makes a deleted Reminder again from the copy held at delete time.
    static let remindersRecreateToolName = "reminders_recreate"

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
            ),
            makeTool(
                name: Self.remindersCompleteToolName,
                description:
                    "Mark a Reminder in Apple Reminders as done (Write). Read it with reminders_list or reminders_get in this Turn first and pass its Reminder ID.",
                parameters: Self.reminderTargetParameters,
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersComplete,
                    actionVerbs: [
                        "done with", "i'm done with", "i am done with", "i've done", "i have done", "i did",
                        "complete", "mark done", "mark as done", "tick off", "check off", "i finished",
                        "i've finished", "i have finished", "finished",
                    ],
                    requiresExplicitContent: false
                ) { args in
                    Self.reminderChangePreview("Complete Reminder", args, settings: settings())
                },
                now: now
            ),
            makeTool(
                name: Self.remindersUncompleteToolName,
                description:
                    "Mark a completed Reminder in Apple Reminders as not done again (Write). Read it with reminders_list (status 'completed') or reminders_get in this Turn first and pass its Reminder ID.",
                parameters: Self.reminderTargetParameters,
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersUncomplete,
                    actionVerbs: [
                        "reopen", "uncomplete", "un-complete", "untick", "uncheck", "mark undone", "mark as undone",
                        "mark incomplete", "mark as incomplete", "mark open", "mark as open",
                    ],
                    requiresExplicitContent: false
                ) { args in
                    Self.reminderChangePreview("Reopen Reminder", args, settings: settings())
                },
                now: now
            ),
            makeTool(
                name: Self.remindersRescheduleToolName,
                description:
                    "Move a Reminder in Apple Reminders to a new due date and time, with its alarm moved to the new due time (Write). Read it with reminders_list or reminders_get in this Turn first and pass its Reminder ID. If the message gives a date but no time, pass due_time '' and the Reminder keeps its time of day. If the message gives no date, still call it with your suggested date and date_words '': it becomes a Proposal.",
                parameters: Self.reminderTargetParameters.merging([
                    "due_date": "New due date as YYYY-MM-DD: the message's date, or your suggested date if it gives none",
                    "due_time": "New due time as HH:mm (24-hour) if the message states one, or '' to keep its time of day",
                    "date_words":
                        "The exact words of the message that give the new date (e.g. 'to Monday'), or '' if it gives none",
                    "time_words":
                        "The exact words of the message that give the new time (e.g. 'at 4'), or '' if it gives none",
                ]) { current, _ in current },
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersReschedule,
                    actionVerbs: [
                        "move", "reschedule", "push", "shift", "postpone", "delay", "bump", "snooze",
                        "change the date", "change the time",
                    ],
                    requiresExplicitContent: false
                ) { args in
                    Self.reminderReschedulePreview(args, settings: settings(), now: now())
                },
                now: now
            ),
            makeTool(
                name: Self.remindersEditToolName,
                description:
                    "Rename a Reminder in Apple Reminders or replace its notes (Write). Read it with reminders_list or reminders_get in this Turn first and pass its Reminder ID.",
                parameters: Self.reminderTargetParameters.merging([
                    "new_title": "The new title, in the user's words from the message, or '' to keep it",
                    "new_notes": "The new notes, in the user's words from the message, or '' to keep them",
                ]) { current, _ in current },
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersEdit,
                    actionVerbs: [
                        "rename", "retitle", "edit", "change the title", "change the name", "change the note",
                        "change the notes", "update the note", "update the notes", "add a note", "add the note",
                    ],
                    requiresExplicitContent: false
                ) { args in
                    var preview = Self.reminderChangePreview("Edit Reminder", args, settings: settings())
                    let newTitle = (args["new_title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let newNotes = (args["new_notes"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !newTitle.isEmpty {
                        preview.details.append(ItemDetail(label: "New title", value: newTitle))
                        preview.summary += ", renamed to '\(newTitle)'"
                    }
                    if !newNotes.isEmpty {
                        preview.details.append(ItemDetail(label: "New notes", value: newNotes))
                    }
                    // The new words must be the user's own.
                    preview.materialFields = [newTitle, newNotes].filter { !$0.isEmpty }
                    if preview.materialFields.isEmpty { preview.materialFields = ["(no change given)"] }
                    return preview
                },
                now: now
            ),
            makeTool(
                name: Self.remindersDeleteToolName,
                description:
                    "Delete a Reminder from Apple Reminders (Write; Undo brings it back as a new Reminder). Read it with reminders_list or reminders_get in this Turn first and pass its Reminder ID.",
                parameters: Self.reminderTargetParameters,
                spec: WriteToolSpec(
                    service: .reminders,
                    kind: .remindersDelete,
                    actionVerbs: ["delete", "remove", "drop", "get rid of", "bin", "scrap"],
                    requiresExplicitContent: false
                ) { args in
                    Self.reminderChangePreview("Delete Reminder", args, settings: settings())
                },
                now: now
            ),
        ]
    }

    /// The arguments every change to an existing Reminder takes.
    static let reminderTargetParameters: [String: String] = [
        "reminder_id": "The Reminder ID from reminders_list or reminders_get in this Turn",
        "title": "The Reminder's title as you read it",
    ]

    /// What a change to an existing Reminder will do, and how the message must name it to run at once.
    static func reminderChangePreview(
        _ action: String,
        _ arguments: [String: String],
        settings: RemindersWriteSettings
    ) -> WriteOperationPreview {
        let identifier = (arguments["reminder_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (arguments["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = title.isEmpty ? identifier : title
        return WriteOperationPreview(
            summary: "\(action): \(shown)",
            details: [ItemDetail(label: "Reminder", value: shown)],
            targetServiceID: identifier.isEmpty ? nil : identifier,
            targetNaming: WriteTargetNaming(
                mustBeUnambiguous: true,
                scopeLabel: RemindersTools.listDetailLabel,
                looseScopeValues: [settings.zweiListTitle]
            )
        )
    }

    /// What a `reminders_reschedule` call will do: the change preview, plus the new due time and the date and time
    /// words it rests on as material fields (as for a create).
    static func reminderReschedulePreview(
        _ arguments: [String: String],
        settings: RemindersWriteSettings,
        now: Date
    ) -> WriteOperationPreview {
        let request = ReminderRescheduleRequest(arguments: arguments)
        var preview = reminderChangePreview("Move Reminder", arguments, settings: settings)
        let dueText: String
        if request.keepsTimeOfDay {
            dueText =
                request.day(settings: settings).map { reminderDayText($0, timeZone: settings.timeZone) + ", same time" }
                ?? "(no date)"
        } else {
            dueText = request.due(hour: 0, minute: 0, settings: settings).map {
                reminderDueText($0, now: now, timeZone: settings.timeZone)
            } ?? "(no date)"
        }
        preview.summary += " to \(dueText)"
        preview.details.append(ItemDetail(label: "New due", value: dueText))
        if request.dateWords.isEmpty {
            preview.details.append(ItemDetail(label: "Date", value: "Suggested by Zwei"))
        }
        var material = [request.dateWords.isEmpty ? suggestedDateMarker : request.dateWords]
        if !request.keepsTimeOfDay {
            material.append(request.timeWords.isEmpty ? unstatedTimeMarker : request.timeWords)
        }
        preview.materialFields = material
        return preview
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

        case Self.remindersCompleteToolName, Self.remindersUncompleteToolName:
            let identifier = try reminderID(arguments)
            let completing = toolName == Self.remindersCompleteToolName
            let saved =
                completing
                ? try await reminders.completeReminder(identifier: identifier)
                : try await reminders.uncompleteReminder(identifier: identifier)
            // Undo is the opposite change. A recurring Reminder keeps its rule either way (#80 checks what EventKit
            // does to the series when one is completed).
            let undo: WriteUndoRecord? =
                allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: completing ? Self.remindersUncompleteToolName : Self.remindersCompleteToolName,
                    undoArguments: ["reminder_id": saved.id, "title": saved.title],
                    summary: completing ? "Mark '\(saved.title)' not done" : "Mark '\(saved.title)' done again",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID,
                summary: completing ? "Reminder done: \(saved.title)" : "Reminder reopened: \(saved.title)",
                url: nil,
                succeeded: true,
                undo: undo
            )

        case Self.remindersRescheduleToolName:
            let settings = remindersSettings()
            let identifier = try reminderID(arguments)
            let request = ReminderRescheduleRequest(arguments: arguments)
            if let problem = request.problem { throw RemindersError.invalidArguments(problem) }
            let current = try await reminders.reminder(identifier: identifier)
            // A date alone keeps the Reminder's time of day, or takes the default nudge time if it had none.
            var hour = settings.nudgeHour
            var minute = settings.nudgeMinute
            if let due = current.dueDate, current.dueIncludesTime {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = settings.timeZone
                hour = calendar.component(.hour, from: due)
                minute = calendar.component(.minute, from: due)
            }
            guard let newDue = request.due(hour: hour, minute: minute, settings: settings) else {
                throw RemindersError.invalidArguments("due_date is required")
            }
            let saved = try await reminders.rescheduleReminder(
                identifier: identifier,
                dueDate: newDue,
                dueIncludesTime: true,
                alarms: Self.alarms(current.alarms, movedFrom: current.dueDate, to: newDue)
            )
            let dueText = Self.reminderDueText(newDue, now: now, timeZone: settings.timeZone)
            let previousText =
                current.dueDate.map { Self.reminderDueText($0, now: now, timeZone: settings.timeZone) } ?? "no date"
            let undo: WriteUndoRecord? =
                allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: Self.remindersRestoreScheduleToolName,
                    undoArguments: [
                        "reminder_id": saved.id,
                        "schedule": try Self.encode(ReminderSchedule(current)),
                    ],
                    summary: "Move '\(saved.title)' back to \(previousText)",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Reminder moved: \(saved.title), \(dueText)", url: nil, succeeded: true,
                undo: undo)

        case Self.remindersRestoreScheduleToolName:
            let identifier = try reminderID(arguments)
            let schedule = try Self.decode(ReminderSchedule.self, from: arguments["schedule"])
            let saved = try await reminders.rescheduleReminder(
                identifier: identifier,
                dueDate: schedule.dueDate,
                dueIncludesTime: schedule.dueIncludesTime,
                alarms: schedule.alarms
            )
            return WriteExecutionResult(
                id: writeID, summary: "Reminder moved back: \(saved.title)", url: nil, succeeded: true, undo: nil)

        case Self.remindersEditToolName:
            let identifier = try reminderID(arguments)
            // The Undo passes `exact` so that empty notes are put back as empty rather than kept.
            let exact = arguments["exact"] == "true"
            let newTitle = exact ? arguments["new_title"] : nonEmpty(arguments["new_title"])
            let newNotes = exact ? arguments["new_notes"] : nonEmpty(arguments["new_notes"])
            guard newTitle != nil || newNotes != nil else {
                throw RemindersError.invalidArguments("new_title or new_notes is required")
            }
            if let newTitle, newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw RemindersError.invalidArguments("a Reminder needs a title")
            }
            let current = try await reminders.reminder(identifier: identifier)
            let saved = try await reminders.editReminder(identifier: identifier, title: newTitle, notes: newNotes)
            let undo: WriteUndoRecord? =
                allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: Self.remindersEditToolName,
                    undoArguments: [
                        "reminder_id": saved.id, "title": saved.title, "new_title": current.title,
                        "new_notes": current.notes, "exact": "true",
                    ],
                    summary: "Put back Reminder '\(current.title)' as it was",
                    expiresAt: expiresAt
                )
                : nil
            let renamed = saved.title == current.title ? "" : " (was '\(current.title)')"
            return WriteExecutionResult(
                id: writeID, summary: "Reminder edited: \(saved.title)\(renamed)", url: nil, succeeded: true,
                undo: undo)

        case Self.remindersDeleteToolName:
            let identifier = try reminderID(arguments)
            // The copy the Undo makes the Reminder again from: read just before the delete, so it is the latest.
            let held = try await reminders.reminder(identifier: identifier)
            try await reminders.deleteReminder(identifier: identifier)
            let undo: WriteUndoRecord? =
                allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: Self.remindersRecreateToolName,
                    undoArguments: ["reminder": try Self.encode(held)],
                    summary: "Bring back Reminder '\(held.title)'",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Reminder deleted: \(held.title)", url: nil, succeeded: true, undo: undo)

        case Self.remindersRecreateToolName:
            let held = try Self.decode(Reminder.self, from: arguments["reminder"])
            let list = try await recreationList(for: held, client: reminders)
            let made = try await reminders.createReminder(ReminderDraft(recreating: held, listID: list.id))
            if held.isCompleted {
                _ = try await reminders.completeReminder(identifier: made.id)
            }
            return WriteExecutionResult(
                id: writeID, summary: "Reminder back: \(made.title)", url: nil, succeeded: true, undo: nil)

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

    /// The list a deleted Reminder comes back to: its own (by id, else by name), else the Zwei list.
    private func recreationList(for held: Reminder, client: any RemindersClient) async throws -> RemindersList {
        let lists = try await client.lists()
        if let same = lists.first(where: { $0.id == held.listID && $0.allowsModifications }) { return same }
        if let named = lists.first(where: {
            $0.allowsModifications && $0.title.caseInsensitiveCompare(held.listTitle) == .orderedSame
        }) {
            return named
        }
        return try await reminderList(named: nil, settings: remindersSettings(), client: client)
    }

    private func reminderID(_ arguments: [String: String]) throws -> String {
        let identifier = required(arguments, "reminder_id")
        guard !identifier.isEmpty else { throw RemindersError.invalidArguments("reminder_id is required") }
        return identifier
    }

    /// A Reminder's alarms once its due time moves from `oldDue` to `newDue`: absolute alarms move with it (all to the
    /// new due time when it had none), alarms relative to the due time stay as they are, and a Reminder with no
    /// alarm gets one at the new due time, so the move still nudges.
    static func alarms(_ alarms: [ReminderAlarm], movedFrom oldDue: Date?, to newDue: Date) -> [ReminderAlarm] {
        let moved = alarms.map { alarm -> ReminderAlarm in
            guard let absolute = alarm.absoluteDate else { return alarm }
            guard let oldDue else { return .at(newDue) }
            return .at(absolute.addingTimeInterval(newDue.timeIntervalSince(oldDue)))
        }
        var unique: [ReminderAlarm] = []
        for alarm in moved where !unique.contains(alarm) { unique.append(alarm) }
        return unique.isEmpty ? [.at(newDue)] : unique
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from text: String?) throws -> Value {
        guard let text, let data = text.data(using: .utf8), let value = try? JSONDecoder().decode(type, from: data)
        else { throw RemindersError.invalidArguments("the Undo record is unreadable") }
        return value
    }

    /// A day as a Proposal shows it when the time of day is kept: "Mon 7 Dec".
    static func reminderDayText(_ day: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: day)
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

/// A Reminder's due time and alarms, as the Undo of a reschedule puts them back.
struct ReminderSchedule: Codable {
    var dueDate: Date?
    var dueIncludesTime: Bool
    var alarms: [ReminderAlarm]

    init(_ reminder: Reminder) {
        dueDate = reminder.dueDate
        dueIncludesTime = reminder.dueIncludesTime
        alarms = reminder.alarms
    }
}

/// The arguments of a `reminders_reschedule` call.
struct ReminderRescheduleRequest {
    var rawDate: String
    var rawTime: String
    var dateWords: String
    var timeWords: String

    init(arguments: [String: String]) {
        func value(_ key: String) -> String {
            (arguments[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        rawDate = value("due_date")
        rawTime = value("due_time")
        dateWords = value("date_words")
        timeWords = value("time_words")
    }

    /// Whether the message gave no time, so the Reminder keeps its time of day.
    var keepsTimeOfDay: Bool { rawTime.isEmpty }

    private var dateParts: [Int]? {
        let parts = rawDate.prefix(10).split(separator: "-").compactMap { Int($0) }
        return parts.count == 3 ? parts : nil
    }

    private var timeParts: (hour: Int, minute: Int)? {
        let parts = rawTime.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) else { return nil }
        return (parts[0], parts[1])
    }

    /// Why the arguments give no due time, if they do not.
    var problem: String? {
        if rawDate.isEmpty { return "due_date is required (pass your suggested date if the message gives none)" }
        if dateParts == nil { return "due_date '\(rawDate)' is not YYYY-MM-DD" }
        if !rawTime.isEmpty && timeParts == nil { return "due_time '\(rawTime)' is not HH:mm" }
        return nil
    }

    /// The new due time: the message's time if it gave one, else `hour`:`minute`, on the new date.
    func due(hour: Int, minute: Int, settings: RemindersWriteSettings) -> Date? {
        guard let dateParts else { return nil }
        let time = timeParts ?? (hour, minute)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = settings.timeZone
        return calendar.date(
            from: DateComponents(
                year: dateParts[0], month: dateParts[1], day: dateParts[2], hour: time.hour, minute: time.minute))
    }

    /// The start of the new date.
    func day(settings: RemindersWriteSettings) -> Date? { due(hour: 0, minute: 0, settings: settings) }
}
