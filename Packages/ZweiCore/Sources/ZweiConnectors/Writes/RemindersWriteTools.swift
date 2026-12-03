import Foundation
import ZweiDomain

/// Reminders Writes on ``WriteToolRegistry``: create, complete, un-complete, reschedule, edit and delete, each with
/// its Undo.
///
/// Permission goes through the usual ``WriteToolSpec`` contract. A create's (and a reschedule's) arguments quote the
/// words of the message that give the date and the time, and those words are its material fields, so the existing
/// check decides: a message with a date (and a time, or none, for the default nudge time) runs at once; a message
/// with no date, or a time the message did not give, leaves a material field unmatched and the Write becomes a
/// Proposal holding Zwei's suggested date. A recurring create works the same way: the quoted words that state the
/// rule ("every first Monday") are material, so a plainly stated rule runs at once, and a vague one ("regularly") or
/// none at all leaves Zwei's suggested rule to a Proposal.
///
/// A change to an existing Reminder targets the Reminder read in the same Turn, under ``WriteTargetNaming``: the
/// message must point at it more clearly than at any other Reminder read, and a Reminder outside the Zwei list must be
/// named by its whole title or its list. Otherwise the change becomes a Proposal naming the Reminder Zwei means, and
/// Confirm re-reads it (its fingerprint) first.
///
/// A Reminder Zwei offers unasked (a dated commitment of the user's spotted in the Chat, an email, a PR or an event) is
/// a create with `suggested` set. Its preview adds a material field no message contains, so it always becomes a
/// Proposal, whatever the message's words say; in a Run every Write is a Proposal already.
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
    static let suggestedRecurrenceMarker = "(repeat suggested by Zwei)"
    static let suggestedReminderMarker = "(Reminder suggested by Zwei)"

    /// Chat system-prompt guidance on suggesting Reminders, included when `reminders_create` is offered.
    public static let reminderSuggestionGuidance =
        "Suggesting Reminders: when the user mentions a commitment of their own with a date or time attached ('I'll send Ben the draft by Thursday', 'I have to renew the passport before Friday'), or an email, PR or event read in this Turn shows one, offer a Reminder even though they did not ask: call reminders_create with suggested 'yes', the due date and time the commitment implies, date_words and time_words as usual, a one-line notes, and source_item if it came from an Item read in this Turn. A suggested Reminder is never set at once: it joins this Turn's Proposal for the user to Confirm, so say briefly that you are offering it. Suggest only commitments that are the user's own (not 'Anna will call on Friday') and dated (not 'I should tidy the garage some day'); not hypotheticals, things already done, or Reminders the user already has; one suggestion per commitment. A Reminder the user asks for ('remind me to…') is an ordinary create, with suggested ''. If the user replies to change a suggested Reminder ('make it Wednesday'), call reminders_create again with the changed values and suggested 'yes': the new Proposal replaces the old one."

    /// Run system-prompt guidance on suggesting Reminders, included when the Run may use `reminders_create`.
    public static let runReminderSuggestionGuidance =
        "Suggesting Reminders: when an email, PR or event you read shows a commitment of the user's with a date or time attached (someone asks them 'can you send this by Thursday?', or they promised something by a date), you may suggest a Reminder: call reminders_create with suggested 'yes', the due date and time it implies, date_words and time_words '' unless the Workflow's own words give them, a one-line notes (e.g. 'From Anna's email of 2 Dec: wants the draft by Thursday'), and source_item set to that Item's ID, so the Reminder links back to it. It joins the Proposal under your Post; mention it in the Post. Suggest only commitments that are the user's own and dated, not every to-do-shaped sentence, and not ones already in their Reminders."

    func remindersWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        let settings = remindersSettings
        return [
            makeTool(
                name: Self.remindersCreateToolName,
                description:
                    "Set a Reminder in Apple Reminders, with an alarm at its due time (Write). Call it once per Reminder: several Reminders in one message are several calls. It goes in the Zwei list unless the message names another list. If the message gives a date but no time, pass due_time '' and the user's default nudge time is used. If the message gives no date, still call it with your suggested date and date_words '': it becomes a Proposal for the user to Confirm. For a repeating Reminder, pass the rule as repeat_rule and its first due date as due_date; if the message asks for a repeat without a plain rule ('regularly', 'every so often'), pass your suggested rule with repeat_words '': it becomes a Proposal.",
                parameters: [
                    "title": "What to be reminded of, in the user's own words from the message (e.g. 'call Anna')",
                    "due_date": "Due date as YYYY-MM-DD: the message's date, or your suggested date if it gives none",
                    "due_time": "Due time as HH:mm (24-hour) if the message states one, or '' for the default nudge time",
                    "date_words":
                        "The exact words of the message that give the date (e.g. 'on Friday', 'tomorrow'), or '' if it gives none",
                    "time_words":
                        "The exact words of the message that give the time (e.g. 'at 9', '4pm'), or '' if it gives none",
                    "list": "The Reminders list the message names (e.g. 'Shopping'), or '' for the Zwei list",
                    "notes":
                        "One line saying where this came from and what was asked, for the Reminder's notes (e.g. 'From Anna's email of 2 Dec: wants the draft by Thursday', or 'From the Chat: before the trip'); Zwei puts the link before it",
                    "source_item":
                        "If this came from an email, PR or event read in this Turn, its Item ID (or its message, PR or event ID); '' if it came from the Chat. Zwei links the Reminder to it",
                    "repeat_rule":
                        "For a repeating Reminder, the rule as an iCalendar RRULE using FREQ (DAILY, WEEKLY, MONTHLY or YEARLY), INTERVAL, BYDAY (e.g. MO,TH, or 1MO for the first Monday, -1FR for the last Friday), BYMONTHDAY, BYMONTH, BYSETPOS and COUNT or UNTIL (YYYYMMDD), e.g. 'FREQ=MONTHLY;BYDAY=1MO'; '' for a one-off Reminder",
                    "repeat_words":
                        "The exact words of the message that state the repeat (e.g. 'every first Monday', 'every weekday'), or '' if it states none plainly",
                    "suggested":
                        "'yes' if you are offering this Reminder unasked, for a dated commitment you spotted (it always becomes a Proposal); '' if the user asked for it",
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
                }.completingArguments { Self.reminderOrigin($0, context: $1) },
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

    /// Fills in a create's link back, so no Reminder Zwei makes is without one. With a `source_item` that names an
    /// Item read in the Turn (by Item ID, or by its service reference), the link is the Item's web link (a Source
    /// entry link if it has none); otherwise it is a `zwei://` link to the Turn's message (a Run's Post, in a Run).
    /// The model's `notes` become the one line of context after it, or a plain "From …" line when it gave none. The
    /// link replaces any `url` the model passed, so it always comes from Source.
    static func reminderOrigin(_ arguments: [String: String], context: ToolContext) -> [String: String] {
        let reference = (arguments["source_item"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var item: (id: EntryID, payload: ItemPayload)?
        if !reference.isEmpty {
            if let match = context.items.first(where: {
                $0.key.description.caseInsensitiveCompare(reference) == .orderedSame
            }) {
                item = (match.key, match.value)
            } else if let match = context.items
                .filter({ $0.value.serviceID == reference })
                .min(by: { $0.key.description < $1.key.description })
            {
                item = (match.key, match.value)
            }
        }

        var completed = arguments
        let link = item.map { $0.payload.url ?? ZweiLink.entry($0.id).url } ?? ZweiLink.entry(context.turn).url
        completed["url"] = link.absoluteString
        // One line: the notes hold the link, then this.
        let given = (arguments["notes"] ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        completed["notes"] = given.isEmpty ? (item.map { "From '\($0.payload.title)'" } ?? "From the Chat") : given
        return completed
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
                looseScopeValues: [settings.zweiListTitle],
                scopeNoun: "list"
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
        if request.dateWords.isEmpty && !request.statesRecurrencePlainly {
            details.append(ItemDetail(label: "Date", value: "Suggested by Zwei"))
        } else if request.usesDefaultTime {
            details.append(ItemDetail(label: "Time", value: "Default nudge time"))
        }
        var repeatSuffix = ""
        if request.repeats {
            let repeatText = request.recurrence.map(\.summary) ?? "(rule not understood)"
            details.append(ItemDetail(label: "Repeats", value: repeatText))
            if !request.statesRecurrencePlainly {
                details.append(ItemDetail(label: "Repeat", value: "Suggested by Zwei"))
            }
            repeatSuffix = ", " + Self.lowercasingFirst(repeatText)
        }
        if !request.notes.isEmpty {
            details.append(ItemDetail(label: "Notes", value: request.notes))
        }
        if let url = request.url {
            details.append(ItemDetail(label: "Link", value: url.absoluteString))
        }
        if request.suggested {
            details.append(ItemDetail(label: "Reminder", value: "Suggested by Zwei"))
        }

        // A plainly stated rule also gives the date: the first due date is the rule's first occurrence.
        let dateWords = request.dateWords.isEmpty && request.statesRecurrencePlainly ? request.repeatWords : request.dateWords
        var material = [dateWords.isEmpty ? suggestedDateMarker : dateWords]
        if !request.usesDefaultTime {
            material.append(request.timeWords.isEmpty ? unstatedTimeMarker : request.timeWords)
        }
        if request.repeats {
            let repeatMaterial = request.statesRecurrencePlainly ? request.repeatWords : suggestedRecurrenceMarker
            if !material.contains(repeatMaterial) { material.append(repeatMaterial) }
        }
        if let listName = request.listName {
            material.append(listName)
        }
        // A suggestion is never the user's request, so it waits for a Proposal even when the message's words would
        // otherwise do.
        if request.suggested {
            material.append(suggestedReminderMarker)
        }
        let listSuffix = request.listName.map { ", in \($0)" } ?? ""
        return WriteOperationPreview(
            summary: "Set Reminder: \(request.title), \(dueText)\(repeatSuffix)\(listSuffix)",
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
            if let problem = request.recurrenceProblem { throw RemindersError.invalidArguments(problem) }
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
                    recurrence: request.recurrence,
                    listID: list.id
                ))
            let dueText = Self.reminderDueText(due, now: now, timeZone: settings.timeZone)
            let repeatSuffix = created.recurrence.map { ", " + Self.lowercasingFirst($0.summary) } ?? ""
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
                summary: "Reminder set: \(request.title), \(dueText)\(repeatSuffix)\(listSuffix)",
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
            // Undo is the opposite change. A recurring Reminder keeps its rule either way (what EventKit does to the
            // series when one is completed is on the design's test-build list).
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

    /// "Every month" as "every month", for the middle of a summary line.
    static func lowercasingFirst(_ text: String) -> String {
        text.prefix(1).lowercased() + text.dropFirst()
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
    /// Whether the call asks for a repeating Reminder.
    var repeats: Bool
    /// The rule `repeat_rule` gives, if it is one Zwei understands.
    var recurrence: ReminderRecurrence?
    /// Why `repeat_rule` is not understood, if it is not.
    var recurrenceProblem: String?
    /// The message's words for the rule; empty when it states none.
    var repeatWords: String
    /// Whether Zwei offers this Reminder unasked, so it must be a Proposal.
    var suggested: Bool

    /// Whether the message states the rule plainly ("every first Monday"), rather than vaguely ("regularly") or not
    /// at all, so the rule is the user's and not Zwei's suggestion.
    var statesRecurrencePlainly: Bool { repeats && ReminderRecurrenceRule.isPlain(repeatWords) }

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
        repeatWords = value("repeat_words")
        let rawSuggested = value("suggested").lowercased()
        suggested = !rawSuggested.isEmpty && !["no", "false", "0", "n"].contains(rawSuggested)
        let rawRule = value("repeat_rule")
        repeats = !rawRule.isEmpty
        recurrence = nil
        recurrenceProblem = nil
        if repeats {
            do {
                recurrence = try ReminderRecurrenceRule.parse(rawRule, timeZone: settings.timeZone)
            } catch {
                recurrenceProblem = "\(error)"
            }
        }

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

/// Reads the `repeat_rule` of a `reminders_create` call (a subset of the iCalendar RRULE, which models know well) into a
/// ``ReminderRecurrence``, and tells a plainly stated rule from a vague one.
enum ReminderRecurrenceRule {
    struct ParseError: Error, CustomStringConvertible {
        let description: String
    }

    private static let weekdayCodes = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]

    /// Parses "FREQ=MONTHLY;BYDAY=1MO" and the like. UNTIL is read as the end of that day in `timeZone`.
    static func parse(_ text: String, timeZone: TimeZone) throws -> ReminderRecurrence {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.uppercased().hasPrefix("RRULE:") { body = String(body.dropFirst(6)) }
        var fields: [String: String] = [:]
        for part in body.split(separator: ";") where !part.trimmingCharacters(in: .whitespaces).isEmpty {
            let pair = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard pair.count == 2, !pair[1].isEmpty else {
                throw ParseError(description: "repeat_rule part '\(part)' is not KEY=VALUE")
            }
            fields[pair[0].uppercased()] = pair[1].uppercased()
        }

        let frequency: ReminderRecurrence.Frequency
        switch fields.removeValue(forKey: "FREQ") {
        case "DAILY": frequency = .daily
        case "WEEKLY": frequency = .weekly
        case "MONTHLY": frequency = .monthly
        case "YEARLY": frequency = .yearly
        case let other?: throw ParseError(description: "repeat_rule FREQ '\(other)' is not DAILY, WEEKLY, MONTHLY or YEARLY")
        case nil: throw ParseError(description: "repeat_rule needs FREQ")
        }

        func integers(_ key: String, allowed: ClosedRange<Int>) throws -> [Int] {
            guard let raw = fields.removeValue(forKey: key) else { return [] }
            return try raw.split(separator: ",").map { item in
                guard let number = Int(item.trimmingCharacters(in: .whitespaces)), number != 0,
                    allowed.contains(abs(number)) || allowed.contains(number)
                else { throw ParseError(description: "repeat_rule \(key) '\(raw)' is out of range") }
                return number
            }
        }

        var interval = 1
        if let raw = fields.removeValue(forKey: "INTERVAL") {
            guard let number = Int(raw), number >= 1 else {
                throw ParseError(description: "repeat_rule INTERVAL '\(raw)' is not a whole number of at least 1")
            }
            interval = number
        }

        var days: [ReminderRecurrence.DayOfWeek] = []
        if let raw = fields.removeValue(forKey: "BYDAY") {
            for item in raw.split(separator: ",") {
                let code = item.trimmingCharacters(in: .whitespaces)
                guard code.count >= 2, let weekday = weekdayCodes[String(code.suffix(2))] else {
                    throw ParseError(description: "repeat_rule BYDAY '\(code)' is not a day such as MO or 1MO")
                }
                let prefix = code.dropLast(2)
                var weekNumber = 0
                if !prefix.isEmpty {
                    guard let number = Int(prefix.hasPrefix("+") ? String(prefix.dropFirst()) : String(prefix)),
                        number != 0, (-5...5).contains(number)
                    else { throw ParseError(description: "repeat_rule BYDAY '\(code)' has no week from -5 to 5") }
                    guard frequency == .monthly || frequency == .yearly else {
                        throw ParseError(description: "repeat_rule BYDAY '\(code)' needs FREQ=MONTHLY or YEARLY")
                    }
                    weekNumber = number
                }
                days.append(ReminderRecurrence.DayOfWeek(weekday: weekday, weekNumber: weekNumber))
            }
        }
        let daysOfTheMonth = try integers("BYMONTHDAY", allowed: 1...31)
        let months = try integers("BYMONTH", allowed: 1...12)
        if months.contains(where: { $0 < 0 }) {
            throw ParseError(description: "repeat_rule BYMONTH must be 1 to 12")
        }
        let setPositions = try integers("BYSETPOS", allowed: 1...366)

        var end: ReminderRecurrence.End?
        if let raw = fields.removeValue(forKey: "COUNT") {
            guard let count = Int(raw), count >= 1 else {
                throw ParseError(description: "repeat_rule COUNT '\(raw)' is not a whole number of at least 1")
            }
            end = .occurrenceCount(count)
        }
        if let raw = fields.removeValue(forKey: "UNTIL") {
            guard end == nil else { throw ParseError(description: "repeat_rule takes COUNT or UNTIL, not both") }
            let digits = raw.filter(\.isNumber)
            guard digits.count >= 8, let year = Int(digits.prefix(4)), let month = Int(digits.dropFirst(4).prefix(2)),
                let day = Int(digits.dropFirst(6).prefix(2))
            else { throw ParseError(description: "repeat_rule UNTIL '\(raw)' is not YYYYMMDD") }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard
                let date = calendar.date(
                    from: DateComponents(year: year, month: month, day: day, hour: 23, minute: 59, second: 59))
            else { throw ParseError(description: "repeat_rule UNTIL '\(raw)' is not a date") }
            end = .date(date)
        }
        fields.removeValue(forKey: "WKST")
        if let unknown = fields.keys.sorted().first {
            throw ParseError(description: "repeat_rule \(unknown) is not supported")
        }
        return ReminderRecurrence(
            frequency: frequency,
            interval: interval,
            daysOfTheWeek: days,
            daysOfTheMonth: daysOfTheMonth,
            monthsOfTheYear: months,
            setPositions: setPositions,
            end: end
        )
    }

    /// Words that ask for a repeat without saying when.
    private static let vagueWords = [
        "regularly", "regular", "often", "sometimes", "occasionally", "periodically", "routinely", "frequently",
        "from time to time", "now and then", "now and again", "every so often", "every once in a while",
        "every now and then", "every few", "a few times", "now & then",
    ]
    /// Words that state when it repeats.
    private static let plainWords = [
        "every", "each", "daily", "weekly", "fortnightly", "biweekly", "monthly", "quarterly", "yearly", "annually",
        "nightly", "weekdays", "weekends", "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays",
        "sundays", "once a", "twice a", "a day", "a week", "a month", "a year", "per day", "per week", "per month",
    ]

    /// Whether `words` (quoted from the message) state a rule plainly: a cue such as "every" or "monthly", and nothing
    /// vague such as "regularly" or "every so often".
    static func isPlain(_ words: String) -> Bool {
        let cleaned = words.lowercased()
            .replacingOccurrences(of: "[^a-z0-9&]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let text = " \(cleaned) "
        func has(_ phrase: String) -> Bool { text.contains(" \(phrase) ") }
        guard !vagueWords.contains(where: has) else { return false }
        return plainWords.contains(where: has)
    }
}
