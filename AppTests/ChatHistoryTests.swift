import Foundation
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

@MainActor @Suite struct ChatHistoryTests {
    @Test func aNewerSyncedReplyDoesNotHideTheLocalPrivateFallback() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("phone"), clock: { Date(timeIntervalSince1970: 1) })
        let other = try SourceStore.open(at: nil, device: DeviceID("mac"), clock: { Date(timeIntervalSince1970: 5) })
        let message = try source.append(.message("Hello"))
        let interrupted = try source.append(NewEntry(
            kind: .reply, target: message.id, text: "", status: .failed(.interrupted),
            author: Brain.private.model, turn: TurnMetadata(origin: .private)))
        let remoteMessage = try other.append(.message("Another conversation"))
        try source.insert(remoteMessage)
        let remoteReply = try other.append(NewEntry(
            kind: .reply, target: remoteMessage.id, text: "Done", status: .complete, author: Brain.hydrogen.model))
        try source.insert(remoteReply)

        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(initial: "test"), alertDelivery: .silent)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]))
        })

        let retry = try #require(model.retryableReply(in: model.timeline))
        #expect(retry.id == interrupted.id)
        #expect(model.wasPrivate(retry))
        #expect(!model.canRetryOnOriginalBrain(retry))
    }

    @Test func prefetchAddsOlderPagesAndFoldsLateReactionsOnce() async throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("test"))
        let oldest = try source.append(.message("First message"))
        for index in 1...250 {
            try source.append(.message("Message \(index)"))
        }
        let reaction = try source.append(.reaction("👍", targeting: oldest.id))
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(), alertDelivery: .silent)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]))
        })

        #expect(model.hasOlder)
        #expect(model.timeline.entries.first?.id != oldest.id)

        async let first: Void = model.loadOlder()
        async let overlapping: Void = model.loadOlder()
        _ = await (first, overlapping)
        #expect(model.window.count >= 2 * AppModel.pageSize)

        await model.loadOlder()
        #expect(!model.hasOlder)
        #expect(model.timeline.entries.first?.id == oldest.id)
        #expect(model.timeline.reactionEmojis(for: oldest.id) == ["👍"])
        #expect(model.window.filter { $0.id == reaction.id }.count == 1)
    }

    @Test func retryingAGeminiFailureWithAutoSelectedDoesNotRunOnPrivate() async throws {
        let savedPrivate = UserDefaults.standard.object(forKey: AppModel.privateOnKey)
        defer {
            if let savedPrivate {
                UserDefaults.standard.set(savedPrivate, forKey: AppModel.privateOnKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AppModel.privateOnKey)
            }
        }
        UserDefaults.standard.set(true, forKey: AppModel.privateOnKey)

        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let message = try source.append(.message("Hello"))
        let failed = try source.append(NewEntry(
            kind: .reply, target: message.id, text: "", status: .failed(.timedOut),
            author: Brain.hydrogen.model, turn: TurnMetadata(origin: .routed)))

        let gemini = ScriptedProvider(id: "google", models: Brain.geminiBrains.map(\.modelID))
        gemini.script(.text("Recovered on Gemini."))
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(initial: "test"), alertDelivery: .silent)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([gemini]))
        })

        #expect(model.isPrivateOn)
        #expect(!model.wasPrivate(failed))
        #expect(model.canRetryOnOriginalBrain(failed, usePrivate: false))

        model.setPrivate(false)
        #expect(!model.isPrivateOn)
        #expect(!model.isPrivateActive)
        model.retry(failed, usePrivate: false)

        for _ in 0..<50 {
            if let latest = try? source.newest(10).last, latest.kind == .reply, latest.id != failed.id {
                #expect(latest.status == .complete)
                #expect(latest.author?.brain?.isGemini == true)
                #expect(latest.turn?.origin == .routed)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Expected retried Gemini reply to complete")
    }
}
