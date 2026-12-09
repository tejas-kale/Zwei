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
        let firstOutput = ToolResultRecord(toolName: "google_search", text: "First result")
        let secondOutput = ToolResultRecord(toolName: "google_search", text: "Second result")
        var failed = reply(to: question, "", at(7, 9), .failed(.providerError("429")))
        failed.toolResults = [firstOutput]
        var retried = reply(to: question, "Second answer.", at(7, 10))
        retried.toolResults = [secondOutput]

        let timeline = ChatTimeline([question, failed, retried], calendar: calendar)

        #expect(timeline.entries.map(\.text) == ["Two", "Second answer."])
        #expect(timeline.lastReply(to: question.id) == retried)
        #expect(timeline.toolOutputs(for: question.id) == [firstOutput, secondOutput])
    }

    @Test func kindsTheChatDoesNotKnowAreKept() {
        let other = SourceEntry(
            kind: EntryKind(rawValue: "reaction"), writtenAt: at(7, 9), device: device, text: "👍")
        #expect(ChatTimeline([other], calendar: calendar).entries == [other])
    }

    @Test func itemEntriesFoldOntoTheirToolCallAboveTheReply() {
        let question = message("Check my mail", at(7, 9))
        let call = SourceEntry(
            kind: .toolCall,
            writtenAt: at(7, 9).addingTimeInterval(1),
            device: device,
            target: question.id,
            text: "gmail_search",
            toolCall: ToolCallPayload(toolName: "gmail_search", arguments: ["query": "rent"])
        )
        let item1 = SourceEntry(
            kind: .item,
            writtenAt: at(7, 9).addingTimeInterval(2),
            device: device,
            target: call.id,
            text: "Rent notice"
        )
        let item2 = SourceEntry(
            kind: .item,
            writtenAt: at(7, 9).addingTimeInterval(3),
            device: device,
            target: call.id,
            text: "Lease renewal"
        )
        let answer = reply(to: question, "Two emails found.", at(7, 9).addingTimeInterval(4))

        let timeline = ChatTimeline([question, call, item1, item2, answer], calendar: calendar)

        #expect(timeline.entries.map(\.id) == [question.id, call.id, answer.id])
        #expect(timeline.items(for: call.id).map(\.id) == [item1.id, item2.id])
    }

    @Test func orphanItemEntriesWithoutVisibleToolCallStayVisible() {
        let missingCallID = EntryID()
        let orphan = SourceEntry(
            kind: .item,
            writtenAt: at(7, 9),
            device: device,
            target: missingCallID,
            text: "Orphan item"
        )
        let timeline = ChatTimeline([orphan], calendar: calendar)
        #expect(timeline.entries == [orphan])
    }

    @Test func memoryUpdatedEntriesStaySilentInChatTimeline() {
        let question = message("Remember I moved to Berlin", at(7, 9))
        let update = SourceEntry(
            kind: .memoryUpdated,
            writtenAt: at(7, 10),
            device: device,
            text: "Recent & Topic notes"
        )
        let timeline = ChatTimeline([question, update], calendar: calendar)
        #expect(timeline.entries.map(\.id) == [question.id])
    }

    @Test func reactionsFoldOntoTheirTargetAndAreNotShownStandalone() {
        let question = message("Hello", at(7, 9))
        let answer = reply(to: question, "Hi there!", at(7, 10))
        let thumbsUp = SourceEntry(
            kind: .reaction,
            writtenAt: at(7, 11),
            device: device,
            target: answer.id,
            text: "👍"
        )
        let heart = SourceEntry(
            kind: .reaction,
            writtenAt: at(7, 12),
            device: DeviceID("mac"),
            target: answer.id,
            text: "❤️"
        )
        let duplicateThumbsUp = SourceEntry(
            kind: .reaction,
            writtenAt: at(7, 13),
            device: DeviceID("mac"),
            target: answer.id,
            text: "👍"
        )

        let timeline = ChatTimeline([question, answer, thumbsUp, heart, duplicateThumbsUp], calendar: calendar)

        #expect(timeline.entries.map(\.id) == [question.id, answer.id])
        #expect(timeline.reactions(for: answer.id).map(\.id) == [thumbsUp.id, heart.id, duplicateThumbsUp.id])
        #expect(timeline.reactionEmojis(for: answer.id) == ["👍", "❤️"])
        #expect(timeline.reactions(for: question.id).isEmpty)
        #expect(timeline.newestReplyID == answer.id)
    }

    @Test func unacknowledgedPostBecomesAcknowledgedOnceReactedTo() {
        let post = SourceEntry(
            kind: .post,
            writtenAt: at(7, 8),
            device: device,
            text: "Morning brief: 3 emails",
            post: PostPayload(workflowID: "Morning brief", workflowName: "Morning brief")
        )
        let before = ChatTimeline([post], calendar: calendar)
        #expect(before.isUnacknowledgedPost(post))

        let ack = SourceEntry(
            kind: .reaction,
            writtenAt: at(7, 9),
            device: device,
            target: post.id,
            text: "👍"
        )
        let after = ChatTimeline([post, ack], calendar: calendar)
        #expect(!after.isUnacknowledgedPost(post))
        #expect(after.entries.map(\.id) == [post.id])
        #expect(after.reactionEmojis(for: post.id) == ["👍"])
    }

    func runPost(_ workflow: String, _ date: Date, supersedes: [EntryID]? = nil) -> SourceEntry {
        SourceEntry(
            kind: .post, writtenAt: date, device: device, text: "\(workflow) post",
            post: PostPayload(workflowID: workflow, workflowName: workflow, supersedes: supersedes))
    }

    @Test func noPostsMeansNoFirstNewPost() {
        let question = message("Hi", at(7, 9))
        let timeline = ChatTimeline([question, reply(to: question, "Hello", at(7, 9))], calendar: calendar)

        #expect(timeline.firstNewPostID == nil)
        #expect(timeline.newPosts.isEmpty)
    }

    @Test func postsOnlyBeforeTheLastMessageAreNotNew() {
        let early = runPost("Brief", at(7, 8))
        let question = message("Hi", at(7, 9))
        let timeline = ChatTimeline([early, question, reply(to: question, "Hello", at(7, 9))], calendar: calendar)

        #expect(timeline.firstNewPostID == nil)
    }

    @Test func theFirstOfThreePostsAfterTheLastMessageIsTheFirstNewPost() {
        let older = message("Earlier", at(7, 7))
        let earlyPost = runPost("Brief", at(7, 8))
        let question = message("Hi", at(7, 9))
        let answer = reply(to: question, "Hello", at(7, 9))
        let first = runPost("Brief", at(7, 10))
        let second = runPost("Inbox", at(7, 11))
        let third = runPost("News", at(7, 12))

        let timeline = ChatTimeline([older, earlyPost, question, answer, first, second, third], calendar: calendar)

        #expect(timeline.firstNewPostID == first.id)
        #expect(timeline.newPosts.map(\.id) == [first.id, second.id, third.id])
    }

    @Test func acknowledgedPostsAfterTheLastMessageAreNotNew() {
        let question = message("Hi", at(7, 9))
        let seen = runPost("Brief", at(7, 10))
        let unseen = runPost("Inbox", at(7, 11))
        let thumbsUp = SourceEntry(kind: .reaction, writtenAt: at(7, 12), device: device, target: seen.id, text: "👍")

        let timeline = ChatTimeline([question, seen, unseen, thumbsUp], calendar: calendar)
        #expect(timeline.firstNewPostID == unseen.id)
        #expect(timeline.newPosts.map(\.id) == [unseen.id])

        let allSeen = ChatTimeline([question, seen, thumbsUp], calendar: calendar)
        #expect(allSeen.firstNewPostID == nil)
    }

    @Test func aSupersededPostIsNotNewButThePostThatSupersedesItIs() {
        let question = message("Hi", at(7, 9))
        let first = runPost("Brief", at(7, 10))
        let later = runPost("Brief", at(7, 11), supersedes: [first.id])

        let timeline = ChatTimeline([question, first, later], calendar: calendar)

        #expect(timeline.firstNewPostID == later.id)
        #expect(timeline.newPosts.map(\.id) == [later.id])
    }

    @Test func withNoMessageEveryUnacknowledgedPostIsNew() {
        let first = runPost("Brief", at(7, 10))
        let timeline = ChatTimeline([first], calendar: calendar)

        #expect(timeline.firstNewPostID == first.id)
    }
}
