import Foundation
import Synchronization
import Testing
import ZweiDomain
@testable import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct WorkingContextAndCompactionTests {
    func makeClock(_ initial: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> (
        read: @Sendable () -> Date, advance: @Sendable (TimeInterval) -> Void
    ) {
        let box = Mutex(initial)
        return (
            read: { box.withLock { $0 } },
            advance: { seconds in box.withLock { $0 = $0.addingTimeInterval(seconds) } }
        )
    }

    func waitForReply(to messageID: SourceEntryID, in source: SourceStore) async throws -> SourceEntry {
        for _ in 0..<400 {
            if let reply = try source.entries(targeting: messageID).last(where: { $0.kind == .reply }) {
                return reply
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    @Test func automaticWarmLimitCompactionRunsWriterBeforeDroppingContext() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        var last: SourceEntryID?
        for index in 0..<8 {
            let message = try source.append(.message("OLD_\(index) " + String(repeating: "context ", count: 200)))
            last = try source.append(NewEntry(
                kind: .reply, target: message.id, text: "OLD_REPLY_\(index)",
                status: .complete, author: Brain.hydrogen.model)).id
        }
        let processedThrough = try #require(last)
        let cursor = Mutex<SourceEntryID?>(nil)
        let preparations = Mutex(0)
        let gemini = ScriptedProvider.gemini(tokensPerSecond: nil)
        gemini.script(.text("Done"))
        let engine = try await TurnRunner.open(TurnRunner.Configuration(
            source: source, providers: .scripted([gemini]),
            workingContext: WorkingContextPolicy(warmMaxTokens: 2_000, keepRecentTokens: 200),
            writerCursor: { cursor.withLock { $0 } },
            prepareForCompaction: {
                preparations.withLock { $0 += 1 }
                cursor.withLock { $0 = processedThrough }
                _ = try? source.append(NewEntry(kind: .memoryUpdated, text: "Core from the warm-limit Writer"))
            }))
        defer { Task { try? await engine.close() } }

        let message = try await engine.send("Current question", force: .hydrogen)
        let reply = try await waitForReply(to: message.id, in: source)
        #expect(reply.status == .complete)
        #expect(preparations.withLock { $0 } > 0)
        let request = try #require(gemini.requests.first)
        let context = request.transcript.map(\.text).joined(separator: "\n")
        #expect(context.contains("[Compacted earlier Chat context]"))
        #expect(context.contains("Core from the warm-limit Writer"))
        #expect(!context.contains("OLD_0"))
        #expect(context.contains("Current question"))
    }

    // MARK: 1. Thinking is medium on every Brain

    @Test func thinkingIsMediumOnEveryBrain() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Lite reply"), .text("Hydrogen reply"), .text("Neon reply"))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(source: source, providers: .scripted([gemini])))
        defer { Task { try? await engine.close() } }

        for brain in Brain.geminiBrains {
            let msg = try await engine.send("Hello \(brain.displayName)", force: brain)
            let reply = try await waitForReply(to: msg.id, in: source)
            #expect(reply.status == .complete)
            #expect(reply.author == brain.model)
            #expect(await engine.currentWorkingThinkingLevel() == "medium")
        }
    }

    @Test func theIPhonesPrivateBudgetIs8KAndTheMacs32K() {
        let iPhone = WorkingContextPolicy.privateBudget(macOS: false)
        #expect(iPhone.maxTokens == 8_000)
        #expect(iPhone.keepRecentTokens == 2_000)
        let mac = WorkingContextPolicy.privateBudget(macOS: true)
        #expect(mac.maxTokens == 32_000)
        #expect(mac.keepRecentTokens == 8_000)
    }

    @Test func workingContextBudgetIsPerBrainWithPlatformPrivateDefaults() {
        let defaultPolicy = WorkingContextPolicy()
        for brain in Brain.geminiBrains {
            let budget = defaultPolicy.budget(for: brain)
            #expect(budget.maxTokens == 128_000)
            #expect(budget.keepRecentTokens == 16_000)
        }

        let privateBudget = defaultPolicy.budget(for: .private)
        #if os(macOS)
            #expect(privateBudget.maxTokens == 32_000)
            #expect(privateBudget.keepRecentTokens == 8_000)
        #else
            #expect(privateBudget.maxTokens == 8_000)
            #expect(privateBudget.keepRecentTokens == 2_000)
        #endif

        let customPolicy = WorkingContextPolicy(
            budgets: [
                .lite: .init(maxTokens: 64_000, keepRecentTokens: 8_000),
                .hydrogen: .init(maxTokens: 128_000, keepRecentTokens: 16_000),
                .neon: .init(maxTokens: 128_000, keepRecentTokens: 16_000),
                .private: .init(maxTokens: 16_000, keepRecentTokens: 4_000),
            ]
        )
        #expect(customPolicy.budget(for: .lite) == .init(maxTokens: 64_000, keepRecentTokens: 8_000))
        #expect(customPolicy.budget(for: .private) == .init(maxTokens: 16_000, keepRecentTokens: 4_000))
    }

    // MARK: 2. Cold detection policy (unit + engine)

    @Test func coldDetectionCoversBrainChangeIdleThresholdAndLowCachedTokens() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let policy = WorkingContextPolicy(
            warmMaxTokens: 128_000,
            keepRecentTokens: 16_000,
            cacheIdleThreshold: { 60 * 60 },
            corePlacement: { .default }
        )

        #expect(policy.warmMaxTokens == 128_000)
        #expect(policy.keepRecentTokens == 16_000)

        let warmPrevious = WorkingContextSnapshot(
            brain: .hydrogen,
            requestAt: now.addingTimeInterval(-30 * 60),
            inputTokens: 1_000,
            cachedTokens: 9_000
        )

        // Same Brain, 30 min idle (< 60 min), 90% cached -> warm.
        #expect(policy.evaluateCold(previous: warmPrevious, currentBrain: .hydrogen, now: now) == nil)

        // Brain changed -> cold.
        #expect(
            policy.evaluateCold(previous: warmPrevious, currentBrain: .neon, now: now)
                == .brainChanged(from: .hydrogen, to: .neon))

        // 60 minutes idle -> cold.
        let idlePrevious = WorkingContextSnapshot(
            brain: .hydrogen,
            requestAt: now.addingTimeInterval(-60 * 60),
            inputTokens: 1_000,
            cachedTokens: 9_000
        )
        let idleReason = policy.evaluateCold(previous: idlePrevious, currentBrain: .hydrogen, now: now)
        if case .idle(let elapsed) = idleReason {
            #expect(elapsed >= 3600)
        } else {
            Issue.record("Expected .idle cold reason, got \(String(describing: idleReason))")
        }

        // Almost no cached tokens last time (e.g. 50 cached out of 5,050 input) -> cold.
        let lowCachePrevious = WorkingContextSnapshot(
            brain: .hydrogen,
            requestAt: now.addingTimeInterval(-5 * 60),
            inputTokens: 5_000,
            cachedTokens: 50
        )
        #expect(
            policy.evaluateCold(previous: lowCachePrevious, currentBrain: .hydrogen, now: now)
                == .lowCacheHit(cachedTokens: 50, totalInputTokens: 5_050))
    }

    // MARK: 3. Per-Turn recording of Core placement, cached tokens and estimated cost

    @Test func eachTurnRecordsCorePlacementCachedTokensAndEstimatedCost() async throws {
        let placementBox = Mutex(CorePlacement.memoryUpdatedEntry)
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let notes = InMemoryNoteStore(notes: [
            TopicNote(id: "core", title: "Core", body: "Lives in Berlin.", updatedAt: Date(), isCore: true)
        ])
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .text("Reply with placement B"),
            usage: ScriptedUsage(input: 1_000, output: 200, cached: 4_000))
        gemini.script(
            .text("Reply with placement A"),
            usage: ScriptedUsage(input: 5_000, output: 150, cached: 0))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                notes: notes,
                providers: .scripted([gemini]),
                workingContext: WorkingContextPolicy(
                    corePlacement: { placementBox.withLock { $0 } }
                )
            ))
        defer { Task { try? await engine.close() } }

        // Turn 1: Placement B (default).
        let msg1 = try await engine.send("First question", force: .hydrogen)
        let reply1 = try await waitForReply(to: msg1.id, in: source)
        #expect(reply1.turn?.corePlacement == .memoryUpdatedEntry)
        #expect(reply1.turn?.cachedTokens == 4_000)
        let expectedCost1 = GeminiPricing.estimateCostUSD(
            brain: .hydrogen, inputTokens: 1_000, outputTokens: 200, cachedTokens: 4_000)
        #expect(abs((reply1.turn?.estimatedCostUSD ?? 0) - expectedCost1) < 1e-9)

        // Switch setting to Placement A (system text).
        placementBox.withLock { $0 = .systemText }
        let msg2 = try await engine.send("Second question", force: .hydrogen)
        let reply2 = try await waitForReply(to: msg2.id, in: source)
        #expect(reply2.turn?.corePlacement == .systemText)
        #expect(reply2.turn?.cachedTokens == 0)
        let expectedCost2 = GeminiPricing.estimateCostUSD(
            brain: .hydrogen, inputTokens: 5_000, outputTokens: 150, cachedTokens: 0)
        #expect(abs((reply2.turn?.estimatedCostUSD ?? 0) - expectedCost2) < 1e-9)
    }

    // MARK: 4. Warm turns do NOT compact; cold turns DO compact before sending

    @Test func warmTurnDoesNotCompactWhileColdTurnsCompactBeforeSending() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)

        // Seed 3 older Turns + a `.memoryUpdated` entry and advance Writer cursor past them.
        let filler = String(repeating: "history-word ", count: 80)  // ~1040 chars (~260 tokens)
        let old1 = try source.append(.message("OLD_ONE \(filler)"))
        clock.advance(60)
        _ = try source.append(NewEntry(kind: .reply, target: old1.id, text: "REPLY_ONE \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)
        let old2 = try source.append(.message("OLD_TWO \(filler)"))
        clock.advance(60)
        let old2Reply = try source.append(NewEntry(kind: .reply, target: old2.id, text: "REPLY_TWO \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)
        _ = try source.append(NewEntry(kind: .memoryUpdated, text: "## Core\n- Lives in Berlin.\n\n## Topic notes\n- Berlin flat"))
        clock.advance(60)

        let notes = InMemoryNoteStore(notes: [
            TopicNote(
                id: "berlin-flat",
                title: "Berlin flat",
                body: "- Signed lease [\(old1.id)].",
                updatedAt: clock.read())
        ])

        let gemini = ScriptedProvider.gemini()
        // Turn 1: initial Hydrogen turn (high cached tokens so Turn 2 is warm).
        gemini.script(.text("ANSWER_1"), usage: ScriptedUsage(input: 500, output: 100, cached: 4_500))
        // Turn 2: warm Hydrogen turn (5 min later, still high cached tokens) -> should NOT compact.
        gemini.script(.text("ANSWER_2"), usage: ScriptedUsage(input: 600, output: 100, cached: 5_000))
        // Turn 3: cold due to Brain change (Hydrogen -> Neon) -> compacts before sending!
        gemini.script(.text("ANSWER_3"), usage: ScriptedUsage(input: 400, output: 100, cached: 3_600))

        let cursorBox = Mutex<SourceEntryID?>(old2Reply.id)
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                notes: notes,
                providers: .scripted([gemini]),
                workingContext: WorkingContextPolicy(
                    warmMaxTokens: 128_000,
                    keepRecentTokens: 200,
                    cacheIdleThreshold: { 60 * 60 }
                ),
                writerCursor: { cursorBox.withLock { $0 } },
                clock: clock.read
            ))
        defer { Task { try? await engine.close() } }

        // Turn 1: Hydrogen
        let m1 = try await engine.send("TURN_ONE", force: .hydrogen)
        _ = try await waitForReply(to: m1.id, in: source)
        let req1Texts = gemini.requests[0].transcript.map(\.text).joined(separator: "\n")
        #expect(req1Texts.contains("OLD_ONE"))

        // Turn 2: 5 minutes later, same Brain (Hydrogen), high cached tokens -> WARM, no compaction!
        clock.advance(5 * 60)
        let m2 = try await engine.send("TURN_TWO", force: .hydrogen)
        _ = try await waitForReply(to: m2.id, in: source)
        let req2Texts = gemini.requests[1].transcript.map(\.text).joined(separator: "\n")
        #expect(req2Texts.contains("OLD_ONE"))
        #expect(req2Texts.contains("TURN_ONE"))

        // Turn 3: Brain changed to Neon -> COLD, compacts before sending!
        // Zero extra model calls for compaction (summary is written by code in beforeCompact).
        clock.advance(60)
        let m3 = try await engine.send("TURN_THREE", force: .neon)
        _ = try await waitForReply(to: m3.id, in: source)
        #expect(gemini.requests.count == 3)

        let req3Texts = gemini.requests[2].transcript.map(\.text).joined(separator: "\n")
        // Dropped OLD_ONE verbatim text (passed by Writer cursor), kept recent TURN_TWO verbatim!
        #expect(!req3Texts.contains("OLD_ONE"))
        #expect(req3Texts.contains("TURN_TWO"))
        // Code-written compaction summary includes dropped date range, notes fed, and latest `.memoryUpdated` entry!
        #expect(req3Texts.contains("Berlin flat"))
        #expect(req3Texts.contains("Lives in Berlin."))
    }

    // MARK: 5. Cold due to idle threshold and low cached tokens

    @Test func idleThresholdAndLowCachedTokensTriggerColdCompaction() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let filler = String(repeating: "context-token ", count: 160)  // ~2240 chars (~560 tokens)
        let old1 = try source.append(.message("EARLY_ENTRY \(filler)"))
        clock.advance(60)
        let old1Reply = try source.append(NewEntry(kind: .reply, target: old1.id, text: "EARLY_REPLY \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)

        let gemini = ScriptedProvider.gemini()
        // Turn 1: high cache hit
        gemini.script(.text("FIRST_ANS"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        // Turn 2: after 61 minutes idle -> cold compaction! Returns almost no cached tokens (10 / 5010).
        gemini.script(.text("SECOND_ANS"), usage: ScriptedUsage(input: 5_000, output: 50, cached: 10))
        // Turn 3: only 1 minute later, same Brain, but Turn 2 had almost no cached tokens -> cold compaction!
        gemini.script(.text("THIRD_ANS"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))

        let cursorBox = Mutex<SourceEntryID?>(old1Reply.id)
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                workingContext: WorkingContextPolicy(
                    warmMaxTokens: 128_000,
                    keepRecentTokens: 650,
                    cacheIdleThreshold: { 60 * 60 }
                ),
                writerCursor: { cursorBox.withLock { $0 } },
                clock: clock.read
            ))
        defer { Task { try? await engine.close() } }

        let m1 = try await engine.send("MSG_1 \(filler)", force: .hydrogen)
        _ = try await waitForReply(to: m1.id, in: source)
        #expect(gemini.requests[0].transcript.map(\.text).joined(separator: "\n").contains("EARLY_ENTRY"))

        // Advance 61 minutes -> idle cold trigger compacts EARLY_ENTRY while keeping MSG_1 (unpassed by cursor).
        clock.advance(61 * 60)
        let m2 = try await engine.send("MSG_2 \(filler)", force: .hydrogen)
        let r2 = try await waitForReply(to: m2.id, in: source)
        let req2 = gemini.requests[1].transcript.map(\.text).joined(separator: "\n")
        #expect(!req2.contains("EARLY_ENTRY"))
        #expect(req2.contains("MSG_1"))

        // Advance cursor past m2's reply, advance only 1 minute, same Brain -> low cached tokens from Turn 2 triggers cold compaction!
        cursorBox.withLock { $0 = r2.id }
        clock.advance(60)
        let m3 = try await engine.send("MSG_3", force: .hydrogen)
        _ = try await waitForReply(to: m3.id, in: source)
        let req3 = gemini.requests[2].transcript.map(\.text).joined(separator: "\n")
        #expect(!req3.contains("MSG_1"))
        #expect(req3.contains("MSG_2"))
    }

    // MARK: 6. Compaction drops ONLY what the Writer's cursor has passed

    @Test func compactionNeverDropsEntriesAfterWritersCursor() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let filler = String(repeating: "payload ", count: 100)

        let e1 = try source.append(.message("PASSED_BY_WRITER \(filler)"))
        clock.advance(60)
        let r1 = try source.append(NewEntry(kind: .reply, target: e1.id, text: "PASSED_REPLY \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)
        let e2 = try source.append(.message("NOT_YET_WRITTEN \(filler)"))
        clock.advance(60)
        _ = try source.append(NewEntry(kind: .reply, target: e2.id, text: "NOT_YET_REPLY \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)
        let e3 = try source.append(.message("RECENT_KEPT \(filler)"))
        clock.advance(60)
        _ = try source.append(NewEntry(kind: .reply, target: e3.id, text: "RECENT_REPLY \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)

        let cursorBox = Mutex<SourceEntryID?>(nil)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("A1"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        // Turn 2: Brain changes to Neon, cursor is still nil -> compaction MUST drop nothing!
        gemini.script(.text("A2"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        // Turn 3: Brain changes back to Hydrogen, cursor is now at r1 -> drops PASSED_BY_WRITER, keeps NOT_YET_WRITTEN and RECENT_KEPT!
        gemini.script(.text("A3"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                workingContext: WorkingContextPolicy(
                    warmMaxTokens: 128_000,
                    keepRecentTokens: 150
                ),
                writerCursor: { cursorBox.withLock { $0 } },
                clock: clock.read
            ))
        defer { Task { try? await engine.close() } }

        let m1 = try await engine.send("TURN_1", force: .hydrogen)
        _ = try await waitForReply(to: m1.id, in: source)

        // Cursor is nil: cold Turn on Neon must keep everything (beforeCompact declines).
        let m2 = try await engine.send("TURN_2", force: .neon)
        _ = try await waitForReply(to: m2.id, in: source)
        let req2 = gemini.requests[1].transcript.map(\.text).joined(separator: "\n")
        #expect(req2.contains("PASSED_BY_WRITER"))
        #expect(req2.contains("NOT_YET_WRITTEN"))
        #expect(req2.contains("RECENT_KEPT"))

        // Advance cursor to r1 (passed e1 & r1, NOT e2 or e3).
        cursorBox.withLock { $0 = r1.id }
        let m3 = try await engine.send("TURN_3", force: .hydrogen)
        _ = try await waitForReply(to: m3.id, in: source)
        let req3 = gemini.requests[2].transcript.map(\.text).joined(separator: "\n")
        #expect(!req3.contains("PASSED_BY_WRITER"))
        #expect(req3.contains("NOT_YET_WRITTEN"))
        #expect(req3.contains("RECENT_KEPT"))
    }

    // MARK: 7. Custom cache-idle threshold & prepareForCompaction hook

    @Test func customCacheIdleThresholdAndPrepareForCompactionRunBeforeCompacting() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: EngineHarness.device, clock: clock.read)
        let filler = String(repeating: "idle-word ", count: 160)

        let old1 = try source.append(.message("PRE_WRITER_ENTRY \(filler)"))
        clock.advance(60)
        let old1Reply = try source.append(
            NewEntry(kind: .reply, target: old1.id, text: "PRE_WRITER_REPLY \(filler)", status: .complete, author: Brain.hydrogen.model))
        clock.advance(60)

        let cursorBox = Mutex<SourceEntryID?>(nil)
        let prepareCalls = Mutex(0)
        let idleThresholdMinutes = Mutex(15)

        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("ANS_1"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))
        gemini.script(.text("ANS_2"), usage: ScriptedUsage(input: 500, output: 50, cached: 4_500))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                workingContext: WorkingContextPolicy(
                    warmMaxTokens: 128_000,
                    keepRecentTokens: 650,
                    cacheIdleThreshold: { TimeInterval(idleThresholdMinutes.withLock { $0 } * 60) }
                ),
                writerCursor: { cursorBox.withLock { $0 } },
                prepareForCompaction: {
                    prepareCalls.withLock { $0 += 1 }
                    // Simulate Writer catching up right before compaction and appending a fresh `.memoryUpdated` entry.
                    _ = try? source.append(NewEntry(kind: .memoryUpdated, text: "## Core\n- Freshly written Core."))
                    cursorBox.withLock { $0 = old1Reply.id }
                },
                clock: clock.read
            ))
        defer { Task { try? await engine.close() } }

        let m1 = try await engine.send("TURN_A \(filler)", force: .hydrogen)
        _ = try await waitForReply(to: m1.id, in: source)
        #expect(prepareCalls.withLock { $0 } == 0)

        // Advance 16 minutes (>= 15-minute custom threshold): cold compaction runs prepareForCompaction first!
        clock.advance(16 * 60)
        let m2 = try await engine.send("TURN_B", force: .hydrogen)
        _ = try await waitForReply(to: m2.id, in: source)

        #expect(prepareCalls.withLock { $0 } == 1)
        let req2 = gemini.requests[1].transcript.map(\.text).joined(separator: "\n")
        #expect(!req2.contains("PRE_WRITER_ENTRY"))
        #expect(req2.contains("TURN_A"))
        #expect(req2.contains("Freshly written Core."))
    }
}
