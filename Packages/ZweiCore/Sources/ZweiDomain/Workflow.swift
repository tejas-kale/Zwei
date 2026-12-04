import Foundation

/// When a Workflow runs: a recurring time of day, every day or on chosen weekdays. Times are in the calendar's time
/// zone (the device's, in the app).
public struct WorkflowSchedule: Hashable, Codable, Sendable {
    /// A day of the week, numbered as `Calendar` numbers them (Sunday = 1).
    public enum Weekday: Int, Hashable, Codable, Sendable, CaseIterable, Comparable {
        case sunday = 1, monday, tuesday, wednesday, thursday, friday, saturday

        public static let workdays: Set<Weekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]

        public static func < (lhs: Weekday, rhs: Weekday) -> Bool { lhs.rawValue < rhs.rawValue }

        var shortName: String {
            switch self {
            case .sunday: "Sun"
            case .monday: "Mon"
            case .tuesday: "Tue"
            case .wednesday: "Wed"
            case .thursday: "Thu"
            case .friday: "Fri"
            case .saturday: "Sat"
            }
        }
    }

    public var hour: Int
    public var minute: Int
    /// The days it runs on; `nil` for every day.
    public var weekdays: Set<Weekday>?

    public init(hour: Int, minute: Int, weekdays: Set<Weekday>? = nil) {
        self.hour = min(23, max(0, hour))
        self.minute = min(59, max(0, minute))
        self.weekdays = (weekdays?.isEmpty ?? true) || weekdays?.count == 7 ? nil : weekdays
    }

    /// The latest due time at or before `now`, looking back at most two weeks.
    public func latestDue(atOrBefore now: Date, calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        for back in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: today),
                let due = dueTime(on: day, calendar: calendar)
            else { continue }
            if due <= now { return due }
        }
        return nil
    }

    /// The first due time strictly after `date`.
    public func nextDue(after date: Date, calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: date)
        for ahead in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: ahead, to: today),
                let due = dueTime(on: day, calendar: calendar)
            else { continue }
            if due > date { return due }
        }
        return nil
    }

    /// Every due time strictly after `start` and at or before `end`, oldest first: the times one late Run covers
    /// (§5.11).
    public func dueTimes(after start: Date, through end: Date, calendar: Calendar = .current) -> [Date] {
        guard start < end else { return [] }
        var times: [Date] = []
        var day = calendar.startOfDay(for: start)
        while day <= end {
            if let due = dueTime(on: day, calendar: calendar), due > start, due <= end { times.append(due) }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return times
    }

    private func dueTime(on day: Date, calendar: Calendar) -> Date? {
        if let weekdays {
            guard let weekday = Weekday(rawValue: calendar.component(.weekday, from: day)), weekdays.contains(weekday)
            else { return nil }
        }
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
    }

    /// A plain sentence: "Every day at 08:00", "Weekdays at 08:00", "Mon, Thu at 18:30".
    public var summary: String {
        let time = String(format: "%02d:%02d", hour, minute)
        guard let weekdays else { return "Every day at \(time)" }
        if weekdays == Weekday.workdays { return "Weekdays at \(time)" }
        if weekdays == [.saturday, .sunday] { return "Weekends at \(time)" }
        let order: [Weekday] = [.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday]
        return order.filter(weekdays.contains).map(\.shortName).joined(separator: ", ") + " at \(time)"
    }
}

/// A stored prompt with a Schedule or a Watch (never both) and the connectors it may use, which Zwei runs on its own
/// (§5.1).
///
/// Workflows live in Source as confirmed ``EntryKind/workflowDraft`` entries, so they sync like the rest of the Chat;
/// ``WorkflowCatalog`` folds them.
public struct Workflow: Hashable, Sendable, Identifiable {
    /// Stable across edits.
    public var id: String
    public var name: String
    public var prompt: String
    /// When it runs, for a scheduled Workflow. Setting it clears ``watch``.
    private enum Trigger: Hashable, Sendable {
        case schedule(WorkflowSchedule)
        case watch(WatchSpec)
    }
    private var trigger: Trigger
    public var schedule: WorkflowSchedule? {
        get { if case .schedule(let value) = trigger { return value }; return nil }
        set { if let newValue { trigger = .schedule(newValue) } }
    }
    /// Connector services its Runs may read, from ``connectorServices``.
    public var connectors: [String]
    /// Restricts Google reads in a scheduled Run. Older Workflows read all connected accounts.
    public var googleAccount: String?
    public var selectedGoogleAccount: String? { watch?.account ?? googleAccount }
    /// A Brain the Workflow always runs on. Unpinned Runs are routed between Lite and Hydrogen; Neon only when pinned.
    public var pinnedBrain: Brain?
    public var isPaused: Bool
    /// When the Workflow was first confirmed; due times before it never run. Set by ``WorkflowCatalog``.
    public var activeSince: Date?
    /// What it watches, for a Watch Workflow. Setting it clears ``schedule``.
    public var watch: WatchSpec? {
        get { if case .watch(let value) = trigger { return value }; return nil }
        set { if let newValue { trigger = .watch(newValue) } }
    }

    /// - Note: A Watch wins when both are given.
    public init(
        id: String = UUID().uuidString, name: String, prompt: String, schedule: WorkflowSchedule? = nil,
        connectors: [String] = [], pinnedBrain: Brain? = nil, isPaused: Bool = false, activeSince: Date? = nil,
        watch: WatchSpec? = nil, googleAccount: String? = nil
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        precondition(watch != nil || schedule != nil, "A Workflow needs a Schedule or a Watch")
        self.trigger = watch.map(Trigger.watch) ?? .schedule(schedule!)
        self.connectors = connectors
        self.googleAccount = googleAccount
        self.pinnedBrain = pinnedBrain
        self.isPaused = isPaused
        self.activeSince = activeSince
    }

    /// The connectors a Workflow may list, in the order the Workflows screen shows them. Reminders can be read (and
    /// changes proposed) in a Run, but is not a Watch source (``WatchSpec/supportedServices``).
    public static let connectorServices: [String] = ["gmail", "calendar", "github", "x", "reminders"]

    /// A connector's name as the Workflows screen shows it: "GitHub", "Reminders".
    public static func connectorDisplayName(_ service: String) -> String {
        switch service {
        case "github": "GitHub"
        case "x": "X"
        default: service.capitalized
        }
    }

    /// A plain sentence for the Schedule or the Watch.
    public var triggerSummary: String {
        if let watch { return "Watching: \(watch.sentence)" }
        return schedule?.summary ?? "No trigger"
    }

    /// The due time a Run should cover now, if any: the latest Schedule time at or before `now` that falls after the
    /// Workflow became active. One late Run covers every missed time since the last (§5.11). A Watch has none: it
    /// runs when a poll finds matches.
    public func dueTime(at now: Date, calendar: Calendar = .current) -> Date? {
        guard !isPaused, let schedule, let due = schedule.latestDue(atOrBefore: now, calendar: calendar) else {
            return nil
        }
        if let activeSince, due < activeSince { return nil }
        return due
    }
}

extension Workflow: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, prompt, schedule, connectors, pinnedBrain, isPaused, activeSince, watch, googleAccount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schedule = try container.decodeIfPresent(WorkflowSchedule.self, forKey: .schedule)
        let watch = try container.decodeIfPresent(WatchSpec.self, forKey: .watch)
        guard (schedule == nil) != (watch == nil) else {
            throw DecodingError.dataCorruptedError(forKey: .schedule, in: container, debugDescription: "A Workflow needs exactly one Schedule or Watch")
        }
        self.init(
            id: try container.decode(String.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            prompt: try container.decode(String.self, forKey: .prompt),
            schedule: schedule,
            connectors: try container.decodeIfPresent([String].self, forKey: .connectors) ?? [],
            pinnedBrain: try container.decodeIfPresent(Brain.self, forKey: .pinnedBrain),
            isPaused: try container.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false,
            activeSince: try container.decodeIfPresent(Date.self, forKey: .activeSince),
            watch: watch, googleAccount: try container.decodeIfPresent(String.self, forKey: .googleAccount))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(prompt, forKey: .prompt)
        try container.encodeIfPresent(schedule, forKey: .schedule)
        try container.encode(connectors, forKey: .connectors)
        try container.encodeIfPresent(pinnedBrain, forKey: .pinnedBrain)
        try container.encode(isPaused, forKey: .isPaused)
        try container.encodeIfPresent(activeSince, forKey: .activeSince)
        try container.encodeIfPresent(watch, forKey: .watch)
        try container.encodeIfPresent(googleAccount, forKey: .googleAccount)
    }
}

/// What a ``EntryKind/workflowDraft`` entry holds: the Workflow as Zwei drafted it (new or edited), or a deletion.
/// It takes effect only once a ``EntryKind/workflowConfirm`` entry points at it.
public struct WatchPreviewItem: Hashable, Codable, Sendable {
    public var title: String
    public var subtitle: String?
    public init(title: String, subtitle: String? = nil) { self.title = title; self.subtitle = subtitle }
}

public struct WorkflowDraftPayload: Hashable, Codable, Sendable {
    public var workflow: Workflow
    public var isDeletion: Bool
    public var previewItems: [WatchPreviewItem]?

    public init(workflow: Workflow, isDeletion: Bool = false, previewItems: [WatchPreviewItem]? = nil) {
        self.workflow = workflow
        self.isDeletion = isDeletion
        self.previewItems = previewItems
    }
}

/// The Workflows in force, folded from Source: each confirmed draft replaces or deletes the Workflow with its id.
public struct WorkflowCatalog: Hashable, Sendable {
    /// Workflows in force, oldest first.
    public let workflows: [Workflow]
    /// Drafts not yet confirmed, oldest first. A newer draft of the same Workflow replaces an older one here.
    public let openDrafts: [SourceEntry]
    private let confirmed: Set<EntryID>

    /// - Parameter entries: Source entries in Source order.
    public init(_ entries: [SourceEntry]) {
        var confirmations: [EntryID: Date] = [:]
        for entry in entries where entry.kind == .workflowConfirm {
            if let target = entry.target, confirmations[target] == nil { confirmations[target] = entry.writtenAt }
        }
        var byID: [String: Workflow] = [:]
        var order: [String] = []
        var open: [String: SourceEntry] = [:]
        for entry in entries where entry.kind == .workflowDraft {
            guard let payload = entry.workflow else { continue }
            let id = payload.workflow.id
            guard let confirmedAt = confirmations[entry.id] else {
                open[id] = entry
                continue
            }
            if open[id].map({ SourceEntry.ordered($0, before: entry) }) ?? false { open[id] = nil }
            if payload.isDeletion {
                byID[id] = nil
                order.removeAll { $0 == id }
                continue
            }
            var workflow = payload.workflow
            workflow.activeSince = byID[id]?.activeSince ?? confirmedAt
            if byID[id] == nil { order.append(id) }
            byID[id] = workflow
        }
        workflows = order.compactMap { byID[$0] }
        openDrafts = open.values.sorted(by: SourceEntry.ordered)
        confirmed = Set(confirmations.keys)
    }

    public func isConfirmed(_ draftID: EntryID) -> Bool { confirmed.contains(draftID) }

    public func workflow(id: String) -> Workflow? { workflows.first { $0.id == id } }
}

/// Whether a Post still needs you.
public enum PostState: Hashable, Sendable {
    case unacknowledged
    /// Reacted to, answered by a related message, or its Proposal confirmed.
    case acknowledged
    /// Folded into a later Post of the same Workflow.
    case superseded(by: EntryID)
}

/// What a Run left in Source before it died or failed: its tool calls and their Items reach Source as the Run goes,
/// but only an attempt that posted shows them. A Run that dies leaves no Post and is redone from scratch (§5.9).
public enum RunLeftovers {
    /// `entries` without the tool calls (and their Items) of Run attempts that have no Post among `entries`.
    public static func removed(from entries: [SourceEntry]) -> [SourceEntry] {
        guard entries.contains(where: { $0.toolCall?.runAttempt != nil }) else { return entries }
        var postAttempts: [EntryID: Int] = [:]
        for entry in entries where entry.kind == .post {
            if let attempt = entry.post?.attempt { postAttempts[entry.id] = attempt }
        }
        var abandoned: Set<EntryID> = []
        for entry in entries where entry.kind == .toolCall {
            guard let attempt = entry.toolCall?.runAttempt else { continue }
            if entry.target.flatMap({ postAttempts[$0] }) != attempt { abandoned.insert(entry.id) }
        }
        guard !abandoned.isEmpty else { return entries }
        return entries.filter { entry in
            !abandoned.contains(entry.id) && !(entry.kind == .item && entry.target.map(abandoned.contains) == true)
        }
    }
}
