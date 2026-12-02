import Foundation
import ZweiDomain

/// Builds Zwei's read-only Google Calendar ``ChatTool``s on top of any ``CalendarClient``.
///
/// Events are returned as ``ItemDraft``s (`service: .calendar`, `kind: .event`) so the engine stores each event as a
/// Source entry with shared full text and renders one card per tool call.
public enum CalendarTools {
    /// System-prompt guidance included when Google Calendar tools are registered.
    public static let citationGuidance =
        "When you answer using Google Calendar events, always mention the event title, date/time and location (if any) of each event you used."

    /// Returns the read-only Google Calendar tools: list events and get event.
    public static func tools(
        client: any CalendarClient,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> [ChatTool] {
        [
            listEventsTool(client: client, now: now),
            getEventTool(client: client),
        ]
    }

    private static func listEventsTool(
        client: any CalendarClient,
        now: @escaping @Sendable () -> Date
    ) -> ChatTool {
        ChatTool(
            name: "calendar_list_events",
            description:
                "List events from the user's primary Google Calendar in a time window (read-only). Returns event details, a preview and an Item ID for each event; call read_item(id, page) if you need more of a long event description.",
            parameters: [
                "time_min":
                    "Start of window in ISO-8601 (e.g. '2026-12-03T00:00:00Z' or '2026-12-03'). Pass '' for now.",
                "time_max":
                    "End of window in ISO-8601 (e.g. '2026-12-10T23:59:59Z' or '2026-12-10'). Pass '' for 7 days after time_min.",
                "query": "Optional free-text search filter across event titles and descriptions. Pass '' for all events.",
            ]
        ) { arguments in
            let currentNow = now()
            let rawMin = arguments["time_min"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawMax = arguments["time_max"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawQuery = arguments["query"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let timeMin = parseDate(rawMin) ?? currentNow
            let timeMax = parseDate(rawMax) ?? timeMin.addingTimeInterval(7 * 24 * 60 * 60)
            let query = rawQuery.isEmpty ? nil : rawQuery

            let events = try await client.listEvents(
                calendarID: "primary",
                timeMin: timeMin,
                timeMax: timeMax,
                query: query,
                maxResults: 25
            )
            guard !events.isEmpty else {
                let suffix = query.map { " matching '\($0)'" } ?? ""
                return ChatToolOutput(text: "No Google Calendar events found\(suffix) in that time window.")
            }
            let text = events.enumerated().map { index, event in
                "[\(index + 1)] \(format(event))"
            }.joined(separator: "\n\n")
            return ChatToolOutput(
                text: text,
                items: events.map(itemDraft(from:))
            )
        }
    }

    private static func getEventTool(client: any CalendarClient) -> ChatTool {
        ChatTool(
            name: "calendar_get_event",
            description:
                "Read the full details of one Google Calendar event by its event ID (read-only). Returns details, a preview and an Item ID; call read_item(id, page) if you need more of the description.",
            parameters: [
                "event_id": "The Google Calendar event ID returned by calendar_list_events",
            ]
        ) { arguments in
            let eventID = arguments["event_id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let event = try await client.getEvent(calendarID: "primary", eventID: eventID)
            return ChatToolOutput(
                text: format(event),
                items: [itemDraft(from: event)]
            )
        }
    }

    /// Converts a ``CalendarEvent`` into an ``ItemDraft`` for Source storage and Item card rendering.
    public static func itemDraft(from event: CalendarEvent) -> ItemDraft {
        let title = event.summary.isEmpty ? "(No title)" : event.summary
        let when = formattedWhen(event)
        var details: [ItemDetail] = []
        if !when.isEmpty {
            details.append(ItemDetail(label: "When", value: when))
        }
        if !event.location.isEmpty {
            details.append(ItemDetail(label: "Location", value: event.location))
        }
        if !event.status.isEmpty && event.status != "confirmed" {
            details.append(ItemDetail(label: "Status", value: event.status))
        }
        if !event.organizer.isEmpty {
            details.append(ItemDetail(label: "Organiser", value: event.organizer))
        }
        if !event.attendees.isEmpty {
            details.append(ItemDetail(label: "Attendees", value: event.attendees.map(\.formatted).joined(separator: ", ")))
        }
        if let hangoutLink = event.hangoutLink {
            details.append(ItemDetail(label: "Meeting link", value: hangoutLink.absoluteString))
        }
        details.append(ItemDetail(label: "Event ID", value: event.id))

        let subtitleParts = [when, event.location].filter { !$0.isEmpty }
        let subtitle = subtitleParts.isEmpty ? nil : subtitleParts.joined(separator: " · ")

        let attachments = event.attachments.map {
            ItemAttachment(name: $0.title, mimeType: $0.mimeType, sizeBytes: nil, reference: $0.fileURL)
        }

        let fullText = format(event)
        let preview = ItemPreview.make(from: event.description, fallback: subtitle ?? title)

        return ItemDraft(
            service: .calendar,
            kind: .event,
            serviceID: event.id,
            title: title,
            subtitle: subtitle,
            details: details,
            preview: preview,
            fullText: fullText,
            url: event.htmlLink ?? event.hangoutLink,
            attachments: attachments
        )
    }

    private static func formattedWhen(_ event: CalendarEvent) -> String {
        if event.isAllDay {
            if event.end.isEmpty || event.end == event.start {
                return "\(event.start) (all day)"
            }
            return "\(event.start) – \(event.end) (all day)"
        }
        if event.end.isEmpty {
            return event.start
        }
        return "\(event.start) – \(event.end)"
    }

    private static func format(_ event: CalendarEvent) -> String {
        var lines: [String] = [
            "Event ID: \(event.id)",
            "Title: \(event.summary.isEmpty ? "(No title)" : event.summary)",
            "When: \(formattedWhen(event))",
        ]
        if !event.location.isEmpty {
            lines.append("Location: \(event.location)")
        }
        if !event.status.isEmpty && event.status != "confirmed" {
            lines.append("Status: \(event.status)")
        }
        if !event.organizer.isEmpty {
            lines.append("Organiser: \(event.organizer)")
        }
        if !event.attendees.isEmpty {
            lines.append("Attendees: \(event.attendees.map(\.formatted).joined(separator: ", "))")
        }
        if let hangoutLink = event.hangoutLink {
            lines.append("Meeting link: \(hangoutLink.absoluteString)")
        }
        if let htmlLink = event.htmlLink {
            lines.append("Link: \(htmlLink.absoluteString)")
        }
        if !event.description.isEmpty {
            lines.append("")
            lines.append(event.description)
        }
        return lines.joined(separator: "\n")
    }

    private static func parseDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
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
