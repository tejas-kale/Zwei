import Foundation

/// The optional "Wake Mac for Workflows" guide (§5.8): a `pmset repeat` command that wakes the Mac two minutes before
/// the earliest daily Run, on the days any Workflow runs, and whether the command you set up still matches.
///
/// macOS keeps one repeating wake event, so one command covers the earliest Run; later Runs that day find the Mac
/// awake or run at its next wake, saying they were late.
public struct WakeMacGuide: Hashable, Sendable {
    /// How long before the earliest Run the Mac wakes.
    public static let lead: Int = 2

    public enum Status: Hashable, Sendable {
        /// No Workflow in force: nothing to wake for.
        case nothingToWake
        /// There are Workflows but you have not said you set the wake up.
        case notSetUp
        /// The command you set up is the one the Workflows need.
        case matches
        /// The Workflows changed since you set it up: run the new command.
        case outdated
        /// You set one up, but no Workflow needs it any more (`sudo pmset repeat cancel` removes it).
        case noLongerNeeded
    }

    /// The command to run in Terminal, or nil when no Workflow is in force.
    public let command: String?

    public init(workflows: [Workflow]) {
        let active = workflows.filter { !$0.isPaused && $0.schedule != nil }
        guard
            let earliest = active.compactMap(\.schedule).min(by: { ($0.hour, $0.minute) < ($1.hour, $1.minute) })
        else {
            command = nil
            return
        }
        var minutes = earliest.hour * 60 + earliest.minute - Self.lead
        var days = active.reduce(into: Set<WorkflowSchedule.Weekday>()) { days, workflow in
            days.formUnion(workflow.schedule?.weekdays ?? Set(WorkflowSchedule.Weekday.allCases))
        }
        if minutes < 0 {
            // Just after midnight: wake the evening before.
            minutes += 24 * 60
            days = Set(days.map { WorkflowSchedule.Weekday(rawValue: ($0.rawValue + 5) % 7 + 1)! })
        }
        let order: [(WorkflowSchedule.Weekday, String)] = [
            (.monday, "M"), (.tuesday, "T"), (.wednesday, "W"), (.thursday, "R"), (.friday, "F"), (.saturday, "S"),
            (.sunday, "U"),
        ]
        let letters = order.filter { days.contains($0.0) }.map(\.1).joined()
        let time = String(format: "%02d:%02d:00", minutes / 60, minutes % 60)
        command = "sudo pmset repeat wakeorpoweron \(letters) \(time)"
    }

    /// Where the guide stands, given the command you last said you set up.
    public func status(applied: String?) -> Status {
        switch (command, applied) {
        case (nil, nil): .nothingToWake
        case (nil, _?): .noLongerNeeded
        case (_?, nil): .notSetUp
        case (let needed?, let applied?): needed == applied ? .matches : .outdated
        }
    }
}
