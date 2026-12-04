import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine
import ZweiLocalModel
import ZweiSource

/// The Private Brain's working context (#98): Private Turns compact at the device's small budget, Gemini's
/// cache-warmth rules do not apply to them, and switching between Private and Gemini is a cold context.
@Suite struct PrivateWorkingContextTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeClock() -> (read: @Sendable () -> Date, advance: @Sendable (TimeInterval) -> Void) {
        let box = Mutex(Self.start)
        return (
            read: { box.withLock { $0 } },
            advance: { seconds in box.withLock { $0 = $0.addingTimeInterval(seconds) } }
        )
    }

    private func waitForReply(to messageID: EntryID, in source: SourceStore) async throws -> SourceEntry {
        for _ in 0..<400 {
            if let reply = try source.entries(targeting: messageID).last(where: { $0.kind == .reply }) {
                return reply
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    private func text(of prompt: LocalPrompt?) -> String {
        guard let prompt else { return "" }
        return ([prompt.instructions] + prompt.messages.map(\.text)).joined(separator: "\n")
    }

    /// Appends one earlier exchange to `source` and returns its reply.
    @discardableResult
    private func seedTurn(_ label: String, in source: SourceStore, clock: (read: @Sendable () -> Date, advance: @Sendable (TimeInterval) -> Void), words: Int = 80) throws -> SourceEntry {
        let filler = String(repeating: "history-word ", count: words)
        let message = try source.append(.message("\(label) \(filler)"))
        clock.advance(60)
        let reply = try source.append(NewEntry(
            kind: .reply, target: message.id, text: "answer-to-\(label.lowercased()) \(filler)", status: .complete,
            author: Brain.hydrogen.model))
        clock.advance(60)
        return reply
    }

    @Test func idleAndUncachedPrivateTurnsStayWarm() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let passed = try seedTurn("OLD_ONE", in: source, clock: clock)
        let local = ScriptedLocalModelRuntime()
        // A local model never reports cached tokens; with Gemini's rules this would read as a cold cache.
        local.script(.text("FIRST"), usage: LocalTokenUsage(inputTokens: 5_000, outputTokens: 50))
        local.script(.text("SECOND"), usage: LocalTokenUsage(inputTokens: 5_000, outputTokens: 50))
        local.script(.text("THIRD"), usage: LocalTokenUsage(inputTokens: 5_000, outputTokens: 50))
        let engine = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([.gemini()]),
            workingContext: WorkingContextPolicy(
                budgets: WorkingContextPolicy.defaultBudgets(
                    private: .init(maxTokens: 128_000, keepRecentTokens: 100)),
                cacheIdleThreshold: { 60 * 60 }),
            writerCursor: { passed.id }, clock: clock.read, localModel: local))
        defer { Task { try? await engine.close() } }

        let first = try await engine.send("TURN_ONE", force: .private)
        _ = try await waitForReply(to: first.id, in: source)

        // One minute later, after a Call with no cached tokens: not cold.
        clock.advance(60)
        let second = try await engine.send("TURN_TWO", force: .private)
        _ = try await waitForReply(to: second.id, in: source)
        #expect(text(of: local.prompts.last).contains("OLD_ONE"))

        // Two hours idle: not cold either.
        clock.advance(2 * 60 * 60)
        let third = try await engine.send("TURN_THREE", force: .private)
        _ = try await waitForReply(to: third.id, in: source)
        #expect(local.prompts.count == 3)
        #expect(text(of: local.prompts.last).contains("OLD_ONE"))
    }

    /// Eight earlier exchanges of ~500 tokens each; the Writer has passed the first six.
    private func seedLongHistory(in source: SourceStore, clock: (read: @Sendable () -> Date, advance: @Sendable (TimeInterval) -> Void)) throws -> EntryID {
        var passed: EntryID?
        for index in 0..<8 {
            let reply = try seedTurn("OLD_\(index)", in: source, clock: clock)
            if index == 5 { passed = reply.id }
        }
        return try #require(passed)
    }

    /// A small Private budget and Gemini's default one.
    private let smallPrivatePolicy = WorkingContextPolicy(
        budgets: WorkingContextPolicy.defaultBudgets(private: .init(maxTokens: 2_000, keepRecentTokens: 300)))

    @Test func privateTurnCompactsAtItsLimitAndKeepsTheNewestEntriesVerbatim() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let passed = try seedLongHistory(in: source, clock: clock)
        let local = ScriptedLocalModelRuntime()
        local.script(.text("Done"))
        let engine = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([.gemini()]), workingContext: smallPrivatePolicy,
            writerCursor: { passed }, clock: clock.read, localModel: local))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("CURRENT_QUESTION", force: .private)
        _ = try await waitForReply(to: message.id, in: source)

        let context = text(of: local.prompts.first)
        #expect(context.contains("[Compacted earlier Chat context]"))
        #expect(!context.contains("OLD_0"))
        #expect(context.contains("OLD_6"))
        #expect(context.contains("OLD_7"))
        #expect(context.contains("CURRENT_QUESTION"))
    }

    @Test func geminiTurnWithTheSameHistoryKeepsItWithinGeminisBudget() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let passed = try seedLongHistory(in: source, clock: clock)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Done"))
        let engine = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([gemini]), workingContext: smallPrivatePolicy,
            writerCursor: { passed }, clock: clock.read, localModel: ScriptedLocalModelRuntime()))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("CURRENT_QUESTION", force: .hydrogen)
        _ = try await waitForReply(to: message.id, in: source)

        let context = try #require(gemini.requests.first).transcript.map(\.text).joined(separator: "\n")
        #expect(!context.contains("[Compacted earlier Chat context]"))
        #expect(context.contains("OLD_0"))
        #expect(context.contains("CURRENT_QUESTION"))
    }

    @Test func switchingBetweenPrivateAndGeminiCompactsBeforeTheNextSend() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let seeded = try seedTurn("OLD_ONE", in: source, clock: clock)
        let compactions = Mutex(0)
        let gemini = ScriptedProvider.gemini()
        // Warm by Gemini's rules: a minute apart with most input cached.
        gemini.script(.text("FIRST"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        gemini.script(.text("THIRD"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        gemini.script(.text("FOURTH"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        let local = ScriptedLocalModelRuntime()
        local.script(.text("SECOND"))
        let roomy = WorkingContextPolicy.Budget(maxTokens: 128_000, keepRecentTokens: 100)
        let engine = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([gemini]),
            workingContext: WorkingContextPolicy(
                budgets: WorkingContextPolicy.defaultBudgets(gemini: roomy, private: roomy)),
            writerCursor: { seeded.id },
            prepareForCompaction: { compactions.withLock { $0 += 1 } },
            clock: clock.read, localModel: local))
        defer { Task { try? await engine.close() } }

        let first = try await engine.send("TURN_ONE", force: .hydrogen)
        _ = try await waitForReply(to: first.id, in: source)
        #expect(gemini.requests[0].transcript.map(\.text).joined(separator: "\n").contains("OLD_ONE"))

        // Gemini -> Private: cold, so it compacts what the Writer has passed before sending.
        clock.advance(60)
        let second = try await engine.send("TURN_TWO", force: .private)
        _ = try await waitForReply(to: second.id, in: source)
        #expect(compactions.withLock { $0 } == 1)
        let privateContext = text(of: local.prompts.first)
        #expect(!privateContext.contains("OLD_ONE"))
        #expect(privateContext.contains("TURN_ONE"))

        // Private -> Gemini: cold again.
        clock.advance(60)
        let third = try await engine.send("TURN_THREE", force: .hydrogen)
        _ = try await waitForReply(to: third.id, in: source)
        #expect(compactions.withLock { $0 } == 2)

        // Gemini -> Gemini on the same Brain, still warm: no compaction.
        clock.advance(60)
        let fourth = try await engine.send("TURN_FOUR", force: .hydrogen)
        _ = try await waitForReply(to: fourth.id, in: source)
        #expect(compactions.withLock { $0 } == 2)
    }
}
