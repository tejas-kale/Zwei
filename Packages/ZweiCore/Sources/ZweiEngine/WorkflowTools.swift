import Foundation
import ZweiConnectors
import ZweiDomain
import ZweiSource

/// The Chat's Workflow tools (§5.2, §5.6): Zwei drafts a Workflow for you to confirm, lists them, and acknowledges a
/// Post when your message relates to it. Give them to ``TurnRunner/Configuration/tools``.
public enum WorkflowTools {
    /// The entry kinds ``WorkflowCatalog`` folds.
    public static let catalogKinds: [EntryKind] = [.workflowDraft, .workflowConfirm]
    /// The entry kinds that decide whether a Post is acknowledged.
    public static let postKinds: [EntryKind] = [.post, .reaction, .postAcknowledge, .proposal, .proposalConfirm]

    public static func make(source: SourceStore, watchPoller: WatchPoller? = nil) -> [ChatTool] {
        let tools: [ChatTool] = [
            ChatTool(
                name: "draft_workflow",
                description:
                    "Draft a new Workflow, or a change to one, for the user to confirm. It runs on the user's Mac at the given time and ends in at most one Post in the Chat; it can read the listed connectors and only propose changes.",
                parameters: [
                    "workflow_id": "\"new\", or the id of the Workflow to change (from list_workflows)",
                    "name": "Short name, e.g. \"Morning brief\"",
                    "prompt": "What each Run should do, written as an instruction to yourself",
                    "time": "Time of day, 24-hour HH:mm",
                    "account": "Google account email only if explicitly requested. Pass an empty string to read all connected accounts.",
                    "days": "\"daily\", \"weekdays\", \"weekends\", or days such as \"mon, thu\"",
                    "connectors": "Comma-separated connectors it may read: gmail, calendar, github, x, reminders; or \"none\"",
                    "brain": "\"auto\" (routed between Lite and Hydrogen), or \"lite\", \"hydrogen\", \"neon\" to pin",
                ]
            ) { arguments, context in
                let existing = try catalog(source)
                let requestedID = (arguments["workflow_id"] ?? "new").trimmingCharacters(in: .whitespaces)
                let previous = requestedID.lowercased() == "new" ? nil : existing.workflow(id: requestedID)
                if requestedID.lowercased() != "new", previous == nil {
                    return "No Workflow has id \(requestedID). Call list_workflows."
                }
                guard let (hour, minute) = parseTime(arguments["time"] ?? "") else {
                    return "Give the time as HH:mm, for example 08:00."
                }
                let workflow = Workflow(
                    id: previous?.id ?? UUID().uuidString,
                    name: nonEmpty(arguments["name"]) ?? previous?.name ?? "Workflow",
                    prompt: nonEmpty(arguments["prompt"]) ?? previous?.prompt ?? "",
                    schedule: WorkflowSchedule(hour: hour, minute: minute, weekdays: parseDays(arguments["days"] ?? "")),
                    connectors: parseConnectors(arguments["connectors"] ?? ""),
                    pinnedBrain: Brain(rawValue: (arguments["brain"] ?? "").lowercased()).flatMap { $0.isGemini ? $0 : nil },
                    isPaused: previous?.isPaused ?? false,
                    googleAccount: arguments["account"].map { nonEmpty($0)?.lowercased() } ?? previous?.selectedGoogleAccount)
                let draft = try source.append(
                    NewEntry(
                        kind: .workflowDraft, target: context.turn, text: describe(workflow),
                        workflow: WorkflowDraftPayload(workflow: workflow)))
                return "Drafted (draft \(draft.id)): \(describe(workflow)). It starts only once the user confirms the card."
            },
            ChatTool(
                name: "draft_watch",
                description: "Draft a Watch Workflow for confirmation, showing the service filter and recent matches.",
                parameters: [
                    "workflow_id": "new, or an existing Workflow id",
                    "name": "Short name",
                    "prompt": "What the Run should do",
                    "service": "gmail, calendar or github (Reminders and X cannot be watched)",
                    "sentence": "Plain sentence describing the Watch",
                    "account": "For Gmail or Calendar, the explicitly requested Google account email. Pass an empty string to watch all accounts.",
                    "filter": "Gmail search, Calendar free text, or GitHub all:true/all:false and participating:true/participating:false (space-separated)",
                    "connectors": "Comma-separated connectors the Run may read (gmail, calendar, github, x, reminders), or none",
                    "brain": "auto, lite, hydrogen or neon"
                ]
            ) { arguments, context in
                let requestedID = (arguments["workflow_id"] ?? "new").trimmingCharacters(in: .whitespaces)
                let previous = requestedID.lowercased() == "new" ? nil : try catalog(source).workflow(id: requestedID)
                if requestedID.lowercased() != "new", previous == nil { return "No Workflow has that id." }
                guard let service = nonEmpty(arguments["service"]), let sentence = nonEmpty(arguments["sentence"]),
                    let filter = arguments["filter"] else { return "Watch preview is unavailable." }
                let account = arguments["account"].map { nonEmpty($0)?.lowercased() } ?? previous?.selectedGoogleAccount
                let spec = WatchSpec(service: service, sentence: sentence, filter: filter,
                                     account: service.lowercased() == "github" ? nil : account)
                guard spec.isSupported else { return unsupportedWatchReply(spec.service) }
                guard let watchPoller else { return "Watch preview is unavailable." }
                let previews: [WatchPreviewItem]
                do { previews = try await watchPoller.preview(spec).map { WatchPreviewItem(title: $0.title, subtitle: $0.subtitle) } }
                catch { return "Could not preview this Watch: \(error.localizedDescription)" }
                let workflow = Workflow(id: previous?.id ?? UUID().uuidString,
                    name: nonEmpty(arguments["name"]) ?? previous?.name ?? "Workflow",
                    prompt: nonEmpty(arguments["prompt"]) ?? previous?.prompt ?? "",
                    connectors: parseConnectors(arguments["connectors"] ?? ""),
                    pinnedBrain: Brain(rawValue: (arguments["brain"] ?? "").lowercased()).flatMap { $0.isGemini ? $0 : nil },
                    isPaused: previous?.isPaused ?? false, watch: spec)
                let draft = try source.append(NewEntry(kind: .workflowDraft, target: context.turn, text: describe(workflow),
                    workflow: WorkflowDraftPayload(workflow: workflow, previewItems: previews)))
                return "Drafted (draft \(draft.id)): \(describe(workflow)). It starts only once the user confirms the card."
            },
            ChatTool(
                name: "draft_workflow_deletion",
                description: "Draft deleting a Workflow, for the user to confirm.",
                parameters: ["workflow_id": "The id of the Workflow to delete (from list_workflows)"]
            ) { arguments, context in
                let id = (arguments["workflow_id"] ?? "").trimmingCharacters(in: .whitespaces)
                guard let workflow = try catalog(source).workflow(id: id) else {
                    return "No Workflow has id \(id). Call list_workflows."
                }
                try source.append(
                    NewEntry(
                        kind: .workflowDraft, target: context.turn, text: "Delete \(workflow.name)",
                        workflow: WorkflowDraftPayload(workflow: workflow, isDeletion: true)))
                return "Drafted deleting \(workflow.name). It is deleted only once the user confirms the card."
            },
            ChatTool(name: "list_workflows", description: "List the user's Workflows with their ids and schedules.") {
                _ in
                let workflows = try catalog(source).workflows
                guard !workflows.isEmpty else { return "No Workflows yet." }
                return workflows.map { "- \($0.id): \(describe($0))\($0.isPaused ? " (paused)" : "")" }
                    .joined(separator: "\n")
            },
            ChatTool(
                name: "acknowledge_post",
                description:
                    "Mark a Post as dealt with because the user's message responds to it, so it leaves \"Needs you\" and is not folded into the Workflow's next Run.",
                parameters: ["post": "The Post's id, or \"latest\" for the newest unacknowledged Post"]
            ) { arguments, context in
                let timeline = ChatTimeline(try source.entries(ofKinds: postKinds))
                let requested = (arguments["post"] ?? "latest").trimmingCharacters(in: .whitespaces)
                let open = timeline.entries.filter { timeline.isUnacknowledgedPost($0) }
                let post =
                    requested.lowercased() == "latest"
                    ? open.last
                    : open.first { $0.id.description.caseInsensitiveCompare(requested) == .orderedSame }
                guard let post else { return "No unacknowledged Post matches." }
                try source.append(NewEntry(kind: .postAcknowledge, target: post.id, text: "Acknowledged"))
                return "Acknowledged the Post."
            },
        ]
        return tools.map { tool in
            guard tool.parameters["account"] != nil else { return tool }
            var tool = tool
            tool.optionalParameters.insert("account")
            return tool
        }
    }

    /// Confirms a Workflow draft from its card: the Workflow (or its change, or deletion) takes effect.
    @discardableResult
    public static func confirmDraft(_ draftID: EntryID, in source: SourceStore) throws -> SourceEntry? {
        guard let draft = try source.entry(draftID), draft.kind == .workflowDraft else { return nil }
        if try catalog(source).isConfirmed(draftID) { return nil }
        return try source.append(NewEntry(kind: .workflowConfirm, target: draftID, text: "Confirmed"))
    }

    public static func catalog(_ source: SourceStore) throws -> WorkflowCatalog {
        WorkflowCatalog(try source.entries(ofKinds: catalogKinds))
    }

    static func describe(_ workflow: Workflow) -> String {
        var parts = ["\(workflow.name), \(workflow.triggerSummary)"]
        parts.append(workflow.connectors.isEmpty ? "no connectors" : "reads " + workflow.connectors.joined(separator: ", "))
        if let account = workflow.selectedGoogleAccount { parts.append("Google account \(account)") }
        if let brain = workflow.pinnedBrain { parts.append("on \(brain.displayName)") }
        return parts.joined(separator: "; ")
    }

    static func parseTime(_ text: String) -> (Int, Int)? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0..<24).contains(hour),
            (0..<60).contains(minute)
        else { return nil }
        return (hour, minute)
    }

    static func parseDays(_ text: String) -> Set<WorkflowSchedule.Weekday>? {
        let lowered = text.lowercased().trimmingCharacters(in: .whitespaces)
        switch lowered {
        case "", "daily", "every day", "everyday": return nil
        case "weekdays", "workdays": return WorkflowSchedule.Weekday.workdays
        case "weekends", "weekend": return [.saturday, .sunday]
        default:
            let names: [String: WorkflowSchedule.Weekday] = [
                "sun": .sunday, "mon": .monday, "tue": .tuesday, "wed": .wednesday, "thu": .thursday, "fri": .friday,
                "sat": .saturday,
            ]
            let days = lowered.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { names[String($0.prefix(3))] }
            return days.isEmpty ? nil : Set(days)
        }
    }

    /// Why a Watch on `service` cannot be drafted. Reminders is no Watch source: its own alarms nudge the user, so a
    /// Reminder falling due never starts a Run.
    static func unsupportedWatchReply(_ service: String) -> String {
        let only = "Only Gmail, Calendar and GitHub can be watched."
        guard service == "reminders" else { return only }
        return only
            + " Reminders cannot be: their own alarms nudge the user. To go through Reminders on a schedule, call draft_workflow with reminders among its connectors."
    }

    static func parseConnectors(_ text: String) -> [String] {
        var seen: [String] = []
        for part in text.lowercased().split(whereSeparator: { $0 == "," || $0 == " " }) {
            let name = String(part)
            if Workflow.connectorServices.contains(name), !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
