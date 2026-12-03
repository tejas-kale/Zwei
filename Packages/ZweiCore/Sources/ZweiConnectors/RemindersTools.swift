import Foundation
import ZweiDomain

/// Builds Zwei's read-only Apple Reminders ``ChatTool``s on top of any ``RemindersClient``.
///
/// Reminders are returned as ``ItemDraft``s (`service: .reminders`, `kind: .reminder`) whose service reference is the
/// Reminder's external identifier, so the engine stores each as a Source entry folded onto its tool call. The full
/// text carries the last-modified date, so each change Zwei sees is a new Item version.
public enum RemindersTools {
    /// System-prompt guidance included when Reminders tools are registered.
    public static let citationGuidance =
        "When you answer using Apple Reminders, mention each Reminder's title, its due date and time (if any) and its list. Reminders reads span every list unless you name one."

    /// The label of the Item detail that holds a Reminder's list, which Reminders change Writes use to tell the Zwei
    /// list from the user's own lists.
    public static let listDetailLabel = "List"

    /// Returns the read-only Reminders tools: list lists, list Reminders and get one Reminder.
    ///
    /// `timeZone` is the one dates are shown and read in (the device's by default).
    public static func tools(
        client: any RemindersClient,
        timeZone: TimeZone = .current
    ) -> [ChatTool] {
        [
            listListsTool(client: client),
            listRemindersTool(client: client, timeZone: timeZone),
            getReminderTool(client: client, timeZone: timeZone),
        ]
    }

    private static func listListsTool(client: any RemindersClient) -> ChatTool {
        ChatTool(
            name: "reminders_list_lists",
            description: "List the user's Apple Reminders lists across every account (read-only)."
        ) { _ in
            let lists = try await client.lists()
            guard !lists.isEmpty else { return ChatToolOutput(text: "No Reminders lists found.") }
            let text = lists.map { list in
                var line = "- \(list.title)"
                if !list.accountTitle.isEmpty { line += " (\(list.accountTitle))" }
                if !list.allowsModifications { line += " [read-only]" }
                return line
            }.joined(separator: "\n")
            return ChatToolOutput(text: text)
        }
    }

    private static func listRemindersTool(client: any RemindersClient, timeZone: TimeZone) -> ChatTool {
        ChatTool(
            name: "reminders_list",
            description:
                "List the user's Apple Reminders (read-only), across every list unless one is named, filtered by completion and an optional due window. Returns details and an Item ID for each Reminder.",
            parameters: [
                "list": "A list's name to read only that list. Pass '' for every list.",
                "status": "'incomplete' (default), 'completed' or 'all'. Pass '' for incomplete.",
                "due_start":
                    "Earliest due time in ISO-8601 (e.g. '2026-12-03T00:00:00Z' or '2026-12-03'). Pass '' for no lower bound (includes overdue).",
                "due_end":
                    "Latest due time in ISO-8601 (a date alone means the end of that day). Pass '' for no upper bound.",
            ]
        ) { arguments in
            let rawList = trimmed(arguments["list"])
            let rawStatus = trimmed(arguments["status"]).lowercased()
            let completion: ReminderCompletionFilter =
                switch rawStatus {
                case "completed", "complete", "done": .completed
                case "all", "any": .any
                default: .incomplete
                }
            let dueStart = parseDate(trimmed(arguments["due_start"]), timeZone: timeZone, endOfDay: false)
            let dueEnd = parseDate(trimmed(arguments["due_end"]), timeZone: timeZone, endOfDay: true)
            let query = ReminderQuery(
                lists: rawList.isEmpty ? nil : [rawList],
                completion: completion,
                dueStart: dueStart,
                dueEnd: dueEnd,
                limit: 50
            )
            let reminders = try await client.reminders(matching: query)
            guard !reminders.isEmpty else {
                let scope = rawList.isEmpty ? "" : " in '\(rawList)'"
                return ChatToolOutput(text: "No \(completion == .any ? "" : "\(completion.rawValue) ")Reminders found\(scope).")
            }
            let text = reminders.enumerated().map { index, reminder in
                "[\(index + 1)] \(format(reminder, timeZone: timeZone))"
            }.joined(separator: "\n\n")
            return ChatToolOutput(text: text, items: reminders.map { itemDraft(from: $0, timeZone: timeZone) })
        }
    }

    private static func getReminderTool(client: any RemindersClient, timeZone: TimeZone) -> ChatTool {
        ChatTool(
            name: "reminders_get",
            description:
                "Read one Apple Reminder by its Reminder ID (read-only). Returns its details and an Item ID.",
            parameters: [
                "reminder_id": "The Reminder ID returned by reminders_list",
            ]
        ) { arguments in
            let identifier = trimmed(arguments["reminder_id"])
            let reminder = try await client.reminder(identifier: identifier)
            return ChatToolOutput(
                text: format(reminder, timeZone: timeZone),
                items: [itemDraft(from: reminder, timeZone: timeZone)]
            )
        }
    }

    /// Converts a ``Reminder`` into an ``ItemDraft`` for Source storage and Item card rendering.
    public static func itemDraft(from reminder: Reminder, timeZone: TimeZone = .current) -> ItemDraft {
        let title = reminder.title.isEmpty ? "(No title)" : reminder.title
        let due = formattedDue(reminder, timeZone: timeZone)
        var details: [ItemDetail] = []
        if let due { details.append(ItemDetail(label: "Due", value: due)) }
        details.append(ItemDetail(label: listDetailLabel, value: reminder.listTitle))
        details.append(ItemDetail(label: "Status", value: status(reminder, timeZone: timeZone)))
        if let recurrence = reminder.recurrence {
            details.append(ItemDetail(label: "Repeats", value: recurrence.summary))
        }
        if !reminder.alarms.isEmpty {
            details.append(ItemDetail(label: "Alarm", value: alarms(reminder, timeZone: timeZone)))
        }
        if let url = reminder.url {
            details.append(ItemDetail(label: "Link", value: url.absoluteString))
        }
        details.append(ItemDetail(label: "Reminder ID", value: reminder.id))

        let subtitle = [due, reminder.listTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return ItemDraft(
            service: .reminders,
            kind: .reminder,
            serviceID: reminder.id,
            title: title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            details: details,
            preview: ItemPreview.make(from: reminder.notes, fallback: subtitle.isEmpty ? title : subtitle),
            fullText: format(reminder, timeZone: timeZone)
        )
    }

    private static func status(_ reminder: Reminder, timeZone: TimeZone) -> String {
        guard reminder.isCompleted else { return "Not completed" }
        guard let completed = reminder.completionDate else { return "Completed" }
        return "Completed \(timestamp(completed, timeZone: timeZone))"
    }

    private static func alarms(_ reminder: Reminder, timeZone: TimeZone) -> String {
        reminder.alarms.map { alarm in
            if let date = alarm.absoluteDate { return timestamp(date, timeZone: timeZone) }
            let offset = Int(alarm.relativeOffset ?? 0)
            if offset == 0 { return "At due time" }
            let minutes = abs(offset) / 60
            return "\(minutes) min \(offset < 0 ? "before" : "after") due time"
        }.joined(separator: ", ")
    }

    private static func formattedDue(_ reminder: Reminder, timeZone: TimeZone) -> String? {
        guard let due = reminder.dueDate else { return nil }
        return reminder.dueIncludesTime ? timestamp(due, timeZone: timeZone) : day(due, timeZone: timeZone)
    }

    private static func format(_ reminder: Reminder, timeZone: TimeZone) -> String {
        var lines: [String] = [
            "Reminder ID: \(reminder.id)",
            "Title: \(reminder.title.isEmpty ? "(No title)" : reminder.title)",
            "List: \(reminder.listTitle)",
            "Due: \(formattedDue(reminder, timeZone: timeZone) ?? "(no date)")",
            "Status: \(status(reminder, timeZone: timeZone))",
        ]
        if let recurrence = reminder.recurrence {
            lines.append("Repeats: \(recurrence.summary)")
        }
        if !reminder.alarms.isEmpty {
            lines.append("Alarm: \(alarms(reminder, timeZone: timeZone))")
        }
        if let url = reminder.url {
            lines.append("Link: \(url.absoluteString)")
        }
        if let modified = reminder.lastModifiedDate {
            lines.append("Last modified: \(timestamp(modified, timeZone: timeZone))")
        }
        if !reminder.notes.isEmpty {
            lines.append("")
            lines.append(reminder.notes)
        }
        return lines.joined(separator: "\n")
    }

    private static func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func timestamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func day(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: date)
    }

    /// Parses an ISO-8601 time or a date alone. A date alone is the start of that day in `timeZone`, or its last
    /// second when `endOfDay` is set.
    private static func parseDate(_ value: String, timeZone: TimeZone, endOfDay: Bool) -> Date? {
        guard !value.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) { return date }
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = timeZone
        dayFormatter.dateFormat = "yyyy-MM-dd"
        guard let start = dayFormatter.date(from: value) else { return nil }
        return endOfDay ? start.addingTimeInterval(24 * 60 * 60 - 1) : start
    }
}
