import Foundation
import Testing
import ZweiDomain

@Suite struct ChatTimelineTests {
    let device = DeviceID("iphone")
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    func at(_ day: Int, _ hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
    }

    func message(_ text: String, _ date: Date) -> SourceEntry {
        SourceEntry(kind: .message, writtenAt: date, device: device, text: text)
    }

    func reply(to message: SourceEntry, _ text: String, _ date: Date, _ status: ReplyStatus = .complete)
        -> SourceEntry
    {
        SourceEntry(kind: .reply, writtenAt: date, device: device, target: message.id, text: text, status: status)
    }

    @Test func entriesAreGroupedByDayWithASeparatorEach() {
        let monday = message("Morning", at(7, 9))
        let mondayReply = reply(to: monday, "Hello", at(7, 9))
        let tuesday = message("Next day", at(8, 23))

        let timeline = ChatTimeline([monday, mondayReply, tuesday], calendar: calendar)

        #expect(timeline.days.map(\.day) == [at(7, 0), at(8, 0)])
        #expect(timeline.days.map { $0.entries.map(\.text) } == [["Morning", "Hello"], ["Next day"]])
    }

    @Test func aRetriedReplyReplacesTheFailedOne() {
        let question = message("Two", at(7, 9))
        let failed = reply(to: question, "", at(7, 9), .failed(.providerError("429")))
        let retried = reply(to: question, "Second answer.", at(7, 10))

        let timeline = ChatTimeline([question, failed, retried], calendar: calendar)

        #expect(timeline.entries.map(\.text) == ["Two", "Second answer."])
        #expect(timeline.lastReply(to: question.id) == retried)
    }

    @Test func kindsTheChatDoesNotKnowAreKept() {
        let other = SourceEntry(
            kind: EntryKind(rawValue: "reaction"), writtenAt: at(7, 9), device: device, text: "👍")
        #expect(ChatTimeline([other], calendar: calendar).entries == [other])
    }
}
