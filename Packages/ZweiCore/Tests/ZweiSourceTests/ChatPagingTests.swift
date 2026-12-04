import Foundation
import Testing
import ZweiDomain
import ZweiSource

/// A tool call writes one entry and then one Item entry per result, so a page boundary can fall between them.
@Suite struct ChatPagingTests {
    let device = DeviceID("mac")

    /// Writes a message, a tool call on it with `count` repository Items, then `after` more messages.
    func storeWithToolCall(items count: Int, after: Int) throws -> (SourceStore, toolCall: SourceEntry) {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = try SourceStore.open(at: nil, device: device, clock: { clock.date })
        clock.advance(1)
        let message = try store.append(.message("List my repos"))
        clock.advance(1)
        let call = try store.append(NewEntry(
            kind: .toolCall, target: message.id, text: "github_list_repos",
            toolCall: ToolCallPayload(toolName: "github_list_repos")))
        for i in 0..<count {
            clock.advance(0.001)
            _ = try store.append(NewEntry(kind: .item, target: call.id, text: "repo \(i)", item: ItemPayload(
                service: .github, kind: .repository, serviceID: "repo-\(i)",
                versionID: ItemVersionID("v\(i)"), title: "repo \(i)", preview: "")))
        }
        for i in 0..<after {
            clock.advance(1)
            _ = try store.append(.message("Later \(i)"))
        }
        return (store, call)
    }

    @Test func newestChatPageReachesBackToTheToolCallOfItsItems() throws {
        let (store, call) = try storeWithToolCall(items: 30, after: 5)

        let page = try store.newestChatPage(10)

        #expect(page.first?.id == call.id)
        #expect(page.filter { $0.kind == .item }.count == 30)
        #expect(page.count == 36)
        #expect(ChatTimeline(page).entries.allSatisfy { $0.kind != .item })
    }

    @Test func olderChatPageReachesBackToTheToolCallOfItsItems() throws {
        let (store, call) = try storeWithToolCall(items: 30, after: 5)
        let newest = try store.newest(5)

        let page = try store.chatPage(before: newest.first!.id, limit: 10)

        #expect(page.first?.id == call.id)
        #expect(page.filter { $0.kind == .item }.count == 30)
    }

    @Test func pageWithoutItemsIsUnchanged() throws {
        let (store, _) = try storeWithToolCall(items: 3, after: 5)

        #expect(try store.newestChatPage(4) == store.newest(4))
    }
}
