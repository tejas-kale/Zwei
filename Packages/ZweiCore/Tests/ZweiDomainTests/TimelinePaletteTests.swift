import Foundation
import Testing
import ZweiDomain

@Suite struct TimelinePaletteTests {
    var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return cal
    }

    /// Wednesday, 2 December 2026, 15:00 CET.
    var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15))!
    }

    func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    @Test func parsesFreeWordsIntoSafeFTS5Query() {
        let query = PaletteQuery.parse("rent contract", now: now, calendar: calendar)
        #expect(query.freeWords == ["rent", "contract"])
        #expect(query.ftsQuery == "\"rent\" \"contract\"")
        #expect(query.brain == nil)
        #expect(query.workflowName == nil)
        #expect(query.date == nil)
        #expect(!query.isEmpty)
    }

    @Test func parsesBrainFilterCaseInsensitively() {
        let lite = PaletteQuery.parse("brain:lite", now: now, calendar: calendar)
        let hydrogen = PaletteQuery.parse("brain:Hydrogen", now: now, calendar: calendar)
        let neon = PaletteQuery.parse("BRAIN:NEON", now: now, calendar: calendar)

        #expect(lite.brain == .lite)
        #expect(hydrogen.brain == .hydrogen)
        #expect(neon.brain == .neon)
        #expect(lite.freeWords.isEmpty)
    }

    @Test func parsesQuotedAndUnquotedWorkflowFilter() {
        let quoted = PaletteQuery.parse(#"from:"Morning brief""#, now: now, calendar: calendar)
        #expect(quoted.workflowName == "Morning brief")
        #expect(quoted.freeWords.isEmpty)

        let unquoted = PaletteQuery.parse("from:Digest", now: now, calendar: calendar)
        #expect(unquoted.workflowName == "Digest")
        #expect(unquoted.freeWords.isEmpty)
    }

    @Test func parsesPlainWordDates() {
        let sep14 = PaletteQuery.parse("14 sep", now: now, calendar: calendar)
        #expect(sep14.date == day(2026, 9, 14))
        #expect(sep14.freeWords.isEmpty)

        let sep14Reversed = PaletteQuery.parse("September 14", now: now, calendar: calendar)
        #expect(sep14Reversed.date == day(2026, 9, 14))

        let yesterday = PaletteQuery.parse("yesterday", now: now, calendar: calendar)
        #expect(yesterday.date == day(2026, 12, 1))

        let today = PaletteQuery.parse("today", now: now, calendar: calendar)
        #expect(today.date == day(2026, 12, 2))

        // 2 Dec 2026 is a Wednesday, so "last friday" is 27 Nov 2026.
        let lastFriday = PaletteQuery.parse("last friday", now: now, calendar: calendar)
        #expect(lastFriday.date == day(2026, 11, 27))
        #expect(lastFriday.freeWords.isEmpty)

        // A month/day ahead of `now` wraps to the previous year (20 Dec 2025 when now is 2 Dec 2026).
        let dec20 = PaletteQuery.parse("20 dec", now: now, calendar: calendar)
        #expect(dec20.date == day(2025, 12, 20))

        // Explicit ISO date.
        let iso = PaletteQuery.parse("2026-08-05", now: now, calendar: calendar)
        #expect(iso.date == day(2026, 8, 5))
    }

    @Test func combinesAllFiltersWithAND() {
        let query = PaletteQuery.parse(
            #"invoice brain:neon from:"Morning brief" last friday"#,
            now: now,
            calendar: calendar
        )
        #expect(query.freeWords == ["invoice"])
        #expect(query.brain == .neon)
        #expect(query.workflowName == "Morning brief")
        #expect(query.date == day(2026, 11, 27))
    }

    @Test func suggestsFiltersDatesAndWorkflowsAsYouType() {
        let workflows = ["Morning brief", "GitHub triage"]

        let empty = PaletteSuggester.suggestions(for: "", knownWorkflows: workflows, now: now, calendar: calendar)
        #expect(empty.contains { $0.completion == "yesterday" })
        #expect(empty.contains { $0.completion == "brain:hydrogen" })
        #expect(empty.contains { $0.completion == #"from:"Morning brief""# })

        let brainPrefix = PaletteSuggester.suggestions(
            for: "rent brain:n", knownWorkflows: workflows, now: now, calendar: calendar
        )
        #expect(brainPrefix.map(\.completion) == ["rent brain:neon"])

        let fromPrefix = PaletteSuggester.suggestions(
            for: "from:mor", knownWorkflows: workflows, now: now, calendar: calendar
        )
        #expect(fromPrefix.map(\.completion) == [#"from:"Morning brief""#])

        let lastPrefix = PaletteSuggester.suggestions(
            for: "last fri", knownWorkflows: workflows, now: now, calendar: calendar
        )
        #expect(lastPrefix.map(\.completion) == ["last friday"])
    }
}
