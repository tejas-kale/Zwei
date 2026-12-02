import Foundation
import Testing
import ZweiDomain

/// The "Wake Mac for Workflows" guide (§5.8): the `pmset repeat` command for two minutes before the earliest daily
/// Run, and whether the one you set up still matches.
@Suite struct WakeMacGuideTests {
    func workflow(
        _ id: String, _ hour: Int, _ minute: Int, days: Set<WorkflowSchedule.Weekday>? = nil, paused: Bool = false
    ) -> Workflow {
        Workflow(
            id: id, name: id, prompt: "", schedule: WorkflowSchedule(hour: hour, minute: minute, weekdays: days),
            isPaused: paused)
    }

    @Test func theCommandWakesTheMacTwoMinutesBeforeTheEarliestRun() {
        let guide = WakeMacGuide(workflows: [workflow("review", 18, 30), workflow("brief", 8, 0)])
        #expect(guide.command == "sudo pmset repeat wakeorpoweron MTWRFSU 07:58:00")
    }

    @Test func itWakesOnlyOnDaysSomeWorkflowRuns() {
        let guide = WakeMacGuide(workflows: [
            workflow("brief", 8, 0, days: WorkflowSchedule.Weekday.workdays),
            workflow("weekly", 9, 15, days: [.saturday]),
        ])
        #expect(guide.command == "sudo pmset repeat wakeorpoweron MTWRFS 07:58:00")
    }

    @Test func aRunJustAfterMidnightWakesTheMacTheEveningBefore() {
        let guide = WakeMacGuide(workflows: [workflow("night", 0, 1, days: [.monday])])
        #expect(guide.command == "sudo pmset repeat wakeorpoweron U 23:59:00")
    }

    @Test func pausedWorkflowsDoNotCountAndNoneLeavesNothingToSetUp() {
        let guide = WakeMacGuide(workflows: [workflow("brief", 8, 0, paused: true)])
        #expect(guide.command == nil)
        #expect(guide.status(applied: nil) == .nothingToWake)
        #expect(guide.status(applied: "sudo pmset repeat wakeorpoweron MTWRFSU 07:58:00") == .noLongerNeeded)
    }

    @Test func theGuideFlagsWhenTheCommandYouSetUpNoLongerMatches() {
        let before = WakeMacGuide(workflows: [workflow("brief", 8, 0)])
        let applied = before.command
        #expect(before.status(applied: nil) == .notSetUp)
        #expect(before.status(applied: applied) == .matches)
        // The brief moves to 07:30.
        let after = WakeMacGuide(workflows: [workflow("brief", 7, 30)])
        #expect(after.status(applied: applied) == .outdated)
    }
}
