import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiSource

@Suite struct TurnRunnerTests {
    @Test func aSentMessageGetsAStreamedReplyFromHydrogenWrittenToSource() async throws {
        let gemini = ScriptedProvider.gemini(tokensPerSecond: 60)
        let answer =
            "Hello from the fake Gemini, which streams this reply a few words at a time so the view can show it growing."
        gemini.script(.text(answer))
        let harness = try await EngineHarness.make(providers: [gemini])

        let message = try await harness.engine.send("Hi")
        let reply = try await harness.settledReply()

        #expect(message.kind == .message)
        #expect(message.text == "Hi")
        #expect(message.device == EngineHarness.device)
        #expect(reply.text == answer)
        #expect(reply.status == .complete)
        #expect(reply.target == message.id)
        #expect(reply.author == Brain.hydrogen.model)
        #expect(try harness.source.newest(10) == [message, reply])
        // A view folding the events sees the reply grow, then end with the whole text.
        let shown = harness.textAsShown(of: message.id)
        #expect(shown.contains { !$0.isEmpty && $0 != answer })
        #expect(shown.allSatisfy { answer.hasPrefix($0) })
        #expect(shown.last == answer)
        #expect(gemini.receivedMessages == ["Hi"])
    }

    @Test func eachTurnsMessageCarriesTheCurrentDateWeekdayTimeAndTimeZone() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Friday is 4 December."))
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        // Thursday 3 December 2026, 12:00 UTC, which is 13:00 in Berlin.
        let now = ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z")!
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source, providers: .scripted([gemini]), clock: { now },
                timeZone: TimeZone(identifier: "Europe/Berlin")!))
        defer { Task { try? await engine.close() } }

        _ = try await engine.send("Which date is Friday?")
        _ = try await eventually(.seconds(10)) { try source.newest(10).last { $0.kind == .reply } }

        #expect(
            gemini.receivedPrompts == [
                "[Now: Thursday 3 December 2026, 13:00, Europe/Berlin (UTC+01:00)]\n\nWhich date is Friday?"
            ])
        // Source keeps the message as written.
        #expect(try source.newest(10).first { $0.kind == .message }?.text == "Which date is Friday?")
    }

    @Test func aReplyIsOnlyInSourceOnceItsTurnEnds() async throws {
        let gemini = ScriptedProvider.gemini(tokensPerSecond: 20)
        gemini.script(.text((1...60).map { "word\($0)" }.joined(separator: " ")))
        let harness = try await EngineHarness.make(providers: [gemini])

        let message = try await harness.engine.send("Tell me a story")
        try await harness.waitForStreaming()
        #expect(try harness.source.newest(10) == [message])
        #expect(await harness.engine.inFlight?.message == message.id)

        try await harness.engine.stop()
        let reply = try await harness.settledReply()
        #expect(try harness.source.newest(10) == [message, reply])
        #expect(await harness.engine.inFlight == nil)
        #expect(harness.events.contains(.replyEnded(message: message.id)))
    }

    @Test func entriesFromAnotherDeviceAreFedToTheModelBeforeTheNextTurn() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Noted."), .text("You parked on level 3."))
        let harness = try await EngineHarness.make(providers: [gemini])
        _ = try await harness.engine.send("Hello")
        _ = try await harness.settledReply(number: 1)

        // The Mac's Turn syncs in.
        let mac = DeviceID("mac")
        let macMessage = SourceEntry(
            kind: .message, writtenAt: Date().addingTimeInterval(1), device: mac, text: "I parked on level 3")
        try harness.source.insert(macMessage)
        try harness.source.insert(
            SourceEntry(
                kind: .reply, writtenAt: Date().addingTimeInterval(2), device: mac, target: macMessage.id,
                text: "Got it.", status: .complete, author: Brain.hydrogen.model))

        _ = try await harness.engine.send("Where did I park?")
        _ = try await harness.settledReply(number: 2)

        #expect(
            gemini.requests.last?.texts == [
                "Hello", "Noted.", "I parked on level 3", "Got it.", "Where did I park?",
            ])
    }

    @Test func anEntrySyncedInBeforeTheNewestRebuildsTheModelsView() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("First."), .text("Second."))
        let harness = try await EngineHarness.make(providers: [gemini])
        let first = try await harness.engine.send("One")
        _ = try await harness.settledReply(number: 1)

        // A Mac message written just after "One" arrives late, so it sorts between "One" and its reply.
        try harness.source.insert(
            SourceEntry(
                kind: .message, writtenAt: first.writtenAt.addingTimeInterval(0.001), device: DeviceID("aa-mac"),
                text: "Meanwhile on the Mac"))
        _ = try await harness.engine.send("Two")
        _ = try await harness.settledReply(number: 2)

        #expect(
            gemini.requests.last?.texts == ["One", "Meanwhile on the Mac", "First.", "Two"])
    }

    @Test func entriesAddedElsewhereReachTheEventStream() async throws {
        let harness = try await EngineHarness.make(providers: [ScriptedProvider.gemini()])
        let synced = SourceEntry(kind: .message, writtenAt: Date(), device: DeviceID("mac"), text: "From the Mac")
        try harness.source.insert(synced)
        let added = try await eventually(.seconds(5)) {
            harness.events.lazy.compactMap { if case .entryAdded(let entry) = $0, entry.id == synced.id { entry } else { nil } }.first
        }
        #expect(added.text == "From the Mac")
    }

    @Test func geminiRunsThroughTheKitsGoogleAdapter() async throws {
        // Nothing listens on port 9, so the adapter's request fails fast, and the Turn ends failed.
        let harness = try await EngineHarness.make(
            providers: .gemini(apiKey: "test-key", baseURL: URL(string: "http://127.0.0.1:9/v1beta")!),
            callTimeout: CallTimeout(idle: .seconds(5), total: .seconds(10)))

        let message = try await harness.engine.send("Hi")
        let reply = try await harness.settledReply(timeout: .seconds(20))

        #expect(reply.target == message.id)
        guard case .failed(.providerError) = reply.status else {
            Issue.record("Expected a provider error, got \(String(describing: reply.status))")
            return
        }
        // Decision-1 fails on port 9 (falls back to Lite), then Lite and Hydrogen fail and it steps up to Neon.
        #expect(reply.author == Brain.neon.model)
        #expect(reply.turn?.origin == .steppedUp(from: .lite))
    }
}
