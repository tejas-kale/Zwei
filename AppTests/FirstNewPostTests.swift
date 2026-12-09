import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// Where the Chat opens: at the first new Post when Posts arrived since the last message, at the end otherwise.
@MainActor @Suite struct FirstNewPostTests {
    func started(_ source: SourceStore) async -> AppModel {
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(), alertDelivery: .silent)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]))
        })
        return model
    }

    @discardableResult
    func appendPost(_ workflow: String, to source: SourceStore) throws -> SourceEntry {
        try source.append(NewEntry(kind: .post, text: "\(workflow) ran",
            post: PostPayload(workflowID: workflow, workflowName: workflow)))
    }

    @Test func launchOpensAtTheFirstOfThreeNewPosts() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let message = try source.append(.message("Anything new?"))
        try source.append(NewEntry(kind: .reply, target: message.id, text: "Not yet.", status: .complete))
        let first = try appendPost("Brief", to: source)
        try appendPost("Inbox", to: source)
        try appendPost("News", to: source)

        let model = await started(source)

        #expect(model.newPosts == AppModel.NewPosts(firstID: first.id, count: 3))
        #expect(model.jumpRequest?.entryID == first.id)
        #expect(model.jumpRequest?.style == .firstNewPost)
        #expect(!model.hasNewer)
        #expect(model.window.contains { $0.id == message.id })
    }

    @Test func launchWithNoNewPostOpensAtTheEnd() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        try appendPost("Brief", to: source)
        let message = try source.append(.message("Thanks"))
        try source.append(NewEntry(kind: .reply, target: message.id, text: "You're welcome.", status: .complete))

        let model = await started(source)

        #expect(model.newPosts == nil)
        #expect(model.jumpRequest == nil)
    }

    @Test func aFirstNewPostOutsideTheLoadedWindowIsLoadedAndJumpedTo() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        try source.append(.message("Good night"))
        let first = try appendPost("Brief", to: source)
        for index in 1...(AppModel.pageSize + 20) {
            try appendPost("Watch \(index)", to: source)
        }

        let model = await started(source)

        #expect(model.newPosts?.firstID == first.id)
        #expect(model.jumpRequest?.entryID == first.id)
        #expect(model.window.contains { $0.id == first.id })
        #expect(model.hasNewer)
    }

    @Test func returningToTheFrontWithNoNewPostDoesNotMoveTheChat() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        try source.append(.message("Hello"))
        try appendPost("Brief", to: source)
        let model = await started(source)
        let opened = model.jumpRequest

        model.leftFront()
        await model.returnedToFront()

        #expect(model.jumpRequest == opened)
    }

    @Test func acknowledgingTheNewestPostWhileAwayDoesNotMoveTheChat() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        try source.append(.message("Hello"))
        try appendPost("Brief", to: source)
        let newest = try appendPost("Inbox", to: source)
        let model = await started(source)
        let opened = model.jumpRequest

        model.leftFront()
        try source.append(.reaction("👍", targeting: newest.id))
        await model.returnedToFront()

        #expect(model.newPosts?.count == 1)
        #expect(model.jumpRequest == opened)
    }

    @Test func anExplicitJumpWhileReturningIsNotOverridden() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let message = try source.append(.message("Hello"))
        let model = await started(source)

        model.leftFront()
        try appendPost("Brief", to: source)
        let returning = Task { await model.returnedToFront() }
        model.jump(to: message.id)
        await returning.value

        #expect(model.jumpRequest?.entryID == message.id)
        #expect(model.jumpRequest?.style == .entry)
    }

    @Test func aPostThatArrivedWhileAwayReopensAtTheFirstNewPost() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        try source.append(.message("Hello"))
        let model = await started(source)
        #expect(model.jumpRequest == nil)

        model.leftFront()
        let arrived = try appendPost("Brief", to: source)
        await model.returnedToFront()

        #expect(model.newPosts == AppModel.NewPosts(firstID: arrived.id, count: 1))
        #expect(model.jumpRequest?.entryID == arrived.id)
        #expect(model.jumpRequest?.style == .firstNewPost)
    }
}
