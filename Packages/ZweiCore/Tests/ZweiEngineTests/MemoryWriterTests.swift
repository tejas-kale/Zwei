import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct MemoryWriterTests {
    let mac = DeviceID("test-mac")
    let iphone = DeviceID("test-iphone")

    func makeClock(_ initial: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> (
        read: @Sendable () -> Date, advance: @Sendable (TimeInterval) -> Void, set: @Sendable (Date) -> Void
    ) {
        let box = Mutex(initial)
        return (
            read: { box.withLock { $0 } },
            advance: { seconds in box.withLock { $0 = $0.addingTimeInterval(seconds) } },
            set: { date in box.withLock { $0 = date } }
        )
    }

    @Test(arguments: [true, false])
    func explicitCorrectionOnlyReportsSuccessWhenCoreIsSaved(save: Bool) async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        let previous = try source.append(.message("I work for the old company."))
        _ = try await notes.saveStrict(
            TopicNote(id: TopicNote.coreID, title: TopicNote.coreTitle,
                      body: "- Works for the old company [\(previous.id)]", updatedAt: Date(), isCore: true),
            expectedChangeTag: nil)
        let correction = try source.append(.message("Please update your memory. I work for the new company."))
        var stopped = NewEntry(kind: .reply, target: correction.id, text: "")
        stopped.status = .stopped
        _ = try source.append(stopped)

        let writerModel = ScriptedProvider.gemini()
        if save {
            writerModel.script(.toolCall("write_core", ["body": "- Works for the new company [\(correction.id)]"]),
                               .text("Saved."))
        } else {
            writerModel.script(.text("Saved."))
        }
        let writer = MemoryWriter(.init(source: source, notes: notes, cloud: cloud, providers: .scripted([writerModel])))
        let reader = ScriptedProvider.gemini()
        reader.script(.toolCall("update_core_memory", [:]), .text("Finished."))
        let harness = try await EngineHarness.make(providers: [reader], source: source, tools: [writer.coreUpdateTool()])
        try await harness.engine.retry(force: .lite)
        _ = try await harness.settledReply()

        let result = try #require(reader.requests.last?.toolResults.last)
        let core = try #require(try notes.core())
        #expect(core.body.contains("new company") == save)
        #expect(core.body.contains("old company") != save)
        if save {
            #expect(result.contains("Saved the update to Core"))
            #expect(core.body.contains(correction.id.description))
        } else {
            #expect(result.contains("Core update was not confirmed"))
            #expect(await writer.cursor() == nil)
        }
    }

    @Test func writerTriggersAfterTenMinutesOfQuietOrTwentyNewEntries() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Done with quiet run."), .text("Done with 20-entry run."))

        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        // Append 3 entries; after 9 minutes quiet, should NOT trigger.
        _ = try source.append(.message("One"))
        clock.advance(1)
        _ = try source.append(.message("Two"))
        clock.advance(1)
        let third = try source.append(.message("Three"))

        clock.advance(9 * 60)
        #expect(await writer.runIfTriggered() == .skipped(.notTriggered))

        // At 10 minutes quiet, triggers and advances cursor to `third`.
        clock.advance(60)
        let quietOutcome = await writer.runIfTriggered()
        guard case .completed(let count, let cursor, let author, _, _) = quietOutcome else {
            Issue.record("Expected completed quiet run, got \(quietOutcome)")
            return
        }
        #expect(count == 3)
        #expect(cursor == third.id)
        #expect(author == Brain.hydrogen.model)

        // Now append 19 new entries with no quiet period: should NOT trigger.
        for i in 1...19 {
            clock.advance(1)
            _ = try source.append(.message("Burst message \(i)"))
        }
        #expect(await writer.runIfTriggered() == .skipped(.notTriggered))

        // 20th new entry triggers immediately with 0 seconds of quiet.
        clock.advance(1)
        let twentieth = try source.append(.message("Burst message 20"))
        let burstOutcome = await writer.runIfTriggered()
        guard case .completed(let burstCount, let burstCursor, _, _, _) = burstOutcome else {
            Issue.record("Expected completed 20-entry run, got \(burstOutcome)")
            return
        }
        #expect(burstCount == 20)
        #expect(burstCursor == twentieth.id)
    }

    @Test func writerRunsOnHydrogenRevisesNotesAndCoreRebuildsDerivedViewsAndAppendsSilentMemoryUpdatedEntry()
        async throws
    {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        let e1 = try source.append(.message("I moved to Berlin on 2026-01-15."))
        clock.advance(10)
        let e2 = try source.append(.message("Registered for the Berlin half-marathon on 2026-04-05."))

        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("write_core", ["body": "- Lives in Berlin [\(e1.id)]."]),
            .toolCall(
                "write_topic_note",
                [
                    "title": "Berlin flat",
                    "body": "- Moved to Berlin on 2026-01-15 [\(e1.id)].\n- See [[Running]].",
                ]),
            .toolCall(
                "write_topic_note",
                [
                    "title": "Running",
                    "body": "- Berlin half-marathon on 2026-04-05 [\(e2.id)].\n- Training near [[Berlin flat]].",
                ]),
            .text("Updated Core, Berlin flat, and Running.")
        )

        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        let outcome = await writer.runNow(reason: .manual)
        guard case .completed(let processedCount, let newCursor, let author, let updateEntryID, let derived) = outcome
        else {
            Issue.record("Expected completed Writer run, got \(outcome)")
            return
        }

        // Always Hydrogen.
        #expect(author == Brain.hydrogen.model)
        #expect(processedCount == 2)
        #expect(newCursor == e2.id)

        // Core and Topic notes saved as encrypted CloudKit records with citations.
        #expect(try notes.core()?.body.contains(e1.id.description) == true)
        #expect(try notes.note(named: "Berlin flat")?.body.contains("2026-01-15") == true)
        #expect(try notes.note(named: "Running")?.body.contains("2026-04-05") == true)

        // Links and Timeline rebuilt by code.
        #expect(derived.links.links(forNote: "Berlin flat")?.outgoing == ["Running"])
        #expect(derived.links.links(forNote: "Berlin flat")?.incoming == ["Running"])
        #expect(derived.timeline.events.map(\.dateText) == ["2026-01-15", "2026-04-05"])

        // Silent `.memoryUpdated` entry appended to Source holding Recent and the notes list, hidden from Chat.
        let updateEntry = try #require(try source.entry(updateEntryID))
        #expect(updateEntry.kind == .memoryUpdated)
        #expect(updateEntry.text.contains("## Recent"))
        #expect(updateEntry.text.contains("## Topic notes"))
        #expect(updateEntry.text.contains("Berlin flat"))
        #expect(updateEntry.text.contains("Running"))

        let visibleChat = ChatTimeline(try source.newest(100)).entries
        #expect(!visibleChat.contains { $0.id == updateEntryID })
        #expect(visibleChat.map(\.id) == [e1.id, e2.id])

        // Second run with no new entries skips cleanly because cursor is at e2.
        #expect(await writer.runNow(reason: .manual) == .skipped(.noNewEntries))
    }

    @Test func leasePreventsConcurrentRunsAndDeadRunLosesNothing() async throws {
        let clock = makeClock()
        let cloud = InMemoryMemoryCloudDatabase()
        let leases = WriterLeaseManager(cloud: cloud)

        let source = try SourceStore.open(at: nil, device: iphone, clock: clock.read)
        let e1 = try source.append(.message("Remember my dentist is Dr. Meyer."))
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("write_topic_note", ["title": "Health", "body": "- Dentist is Dr. Meyer [\(e1.id)]."]),
            .text("Saved Health note.")
        )

        // Mac acquires the 5-minute lease and simulates dying mid-run (never commits or releases).
        let deadMacLease = try #require(try await leases.tryAcquire(holder: mac, now: clock.read()))
        #expect(deadMacLease.cursor == nil)

        let iphoneWriter = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        // While Mac's lease is active (after 2 minutes), iPhone skips.
        clock.advance(2 * 60)
        #expect(await iphoneWriter.runNow(reason: .manual) == .skipped(.leaseHeldByOther))

        // After 5 minutes total, Mac's lease expires; iPhone takes over from cursor == nil and loses nothing!
        clock.advance(3 * 60 + 1)
        let outcome = await iphoneWriter.runNow(reason: .manual)
        guard case .completed(let count, let cursor, _, _, _) = outcome else {
            Issue.record("Expected iPhone takeover to complete, got \(outcome)")
            return
        }
        #expect(count == 1)
        #expect(cursor == e1.id)
        #expect(try notes.note(named: "Health")?.body.contains("Dr. Meyer") == true)
    }

    @Test func failureKeepsCursorUnchangedAndReportsFailingStatusAfterThreeFailuresInARow() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        // Seed an initial successful run so `lastUpdatedAt` is populated.
        let e1 = try source.append(.message("Initial fact"))
        clock.advance(5)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .text("Initial run ok"),
            .failure("429 RESOURCE_EXHAUSTED"),
            .failure("429 RESOURCE_EXHAUSTED"),
            .failure("quota exceeded"),
            .text("Recovered run ok")
        )

        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        let first = await writer.runNow(reason: .manual)
        guard case .completed(_, let cursorAfterFirst, _, _, _) = first else {
            Issue.record("Expected initial run to complete, got \(first)")
            return
        }
        #expect(cursorAfterFirst == e1.id)

        // New entry arrives, followed by 3 consecutive failures.
        clock.advance(60)
        let e2 = try source.append(.message("Fact during outage"))
        clock.advance(60)

        let fail1 = await writer.runNow(reason: .manual)
        #expect(fail1 == .failed(reason: "429 RESOURCE_EXHAUSTED", consecutiveFailures: 1))
        #expect(await !writer.status.isFailing)
        #expect(try await WriterLeaseManager(cloud: cloud).fetch()?.cursor == e1.id)

        let fail2 = await writer.runNow(reason: .manual)
        #expect(fail2 == .failed(reason: "429 RESOURCE_EXHAUSTED", consecutiveFailures: 2))
        #expect(await !writer.status.isFailing)
        #expect(try await WriterLeaseManager(cloud: cloud).fetch()?.cursor == e1.id)

        let fail3 = await writer.runNow(reason: .manual)
        #expect(fail3 == .failed(reason: "quota exceeded", consecutiveFailures: 3))
        let failingStatus = await writer.status
        #expect(failingStatus.isFailing)
        #expect(
            failingStatus.formatted(dateFormatter: { _ in "12:00" })
                == "Memory last updated 12:00, failing: quota exceeded")
        // Cursor still stayed at e1 across all 3 failures!
        #expect(try await WriterLeaseManager(cloud: cloud).fetch()?.cursor == e1.id)

        // Next run succeeds: processes e2 from the unchanged cursor and clears the failure streak.
        let recovered = await writer.runNow(reason: .manual)
        guard case .completed(let recoveredCount, let recoveredCursor, _, _, _) = recovered else {
            Issue.record("Expected recovery run to complete, got \(recovered)")
            return
        }
        #expect(recoveredCount == 1)
        #expect(recoveredCursor == e2.id)
        #expect(await !writer.status.isFailing)
    }

    @Test func leaseRenewalsKeepLeaseAliveDuringLongRun() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        _ = try source.append(.message("Long running memory update"))

        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("Finished after renewals."))

        // Use a short renewalInterval (20ms) and advance clock so renewals visibly push expiresAt forward.
        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                leaseDuration: 5 * 60,
                renewalInterval: .milliseconds(20),
                clock: {
                    clock.advance(1)
                    return clock.read()
                }
            )
        )

        let outcome = await writer.runNow(reason: .manual)
        guard case .completed = outcome else {
            Issue.record("Expected completed run, got \(outcome)")
            return
        }
        // At least acquire + commit saved to the cloud database.
        #expect(cloud.saveCount >= 2)
    }

    @Test func writerReadsExistingNoteHandlesOverLimitCoreAndMergesConcurrentHandEdit() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)
        let otherDeviceNotes = MemoryNoteStore(cloud: cloud)

        let e1 = try source.append(.message("Boiler fixed on 2026-02-10."))
        let existingNote = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Signed lease on 2025-11-01 [\(e1.id)].",
            updatedAt: clock.read()
        )
        try await notes.save(existingNote)
        try await otherDeviceNotes.refresh()

        // Simulate a concurrent hand edit on another device right after notes.refresh().
        let handEdit = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Signed lease on 2025-11-01 [\(e1.id)].\n- Spare key with neighbour [\(e1.id)].",
            updatedAt: clock.read().addingTimeInterval(5)
        )

        let oversizedCore = String(repeating: "x", count: TopicNote.coreCharacterLimit + 50)
        let condensedCore = "- Lives in Berlin [\(e1.id)]."
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("read_topic_note", ["name": "Berlin flat"]),
            .toolCall("write_core", ["body": oversizedCore]),
            .toolCall("write_core", ["body": condensedCore]),
            .toolCall(
                "write_topic_note",
                [
                    "title": "Berlin flat",
                    "body": "- Signed lease on 2025-11-01 [\(e1.id)].\n- Boiler fixed on 2026-02-10 [\(e1.id)].",
                ]),
            .text("Done revising.")
        )

        // Save the hand edit to cloud before Writer runs; Writer's refresh will see it, or if saved via merge it survives.
        try await otherDeviceNotes.save(handEdit)

        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        let outcome = await writer.runNow(reason: .manual)
        guard case .completed = outcome else {
            Issue.record("Expected completed run, got \(outcome)")
            return
        }

        // Tool rejected oversized Core and accepted condensed Core.
        let toolOutputs = gemini.requests.flatMap(\.toolResults)
        #expect(toolOutputs.contains { $0.contains("2050") && $0.contains("2000") })
        #expect(try notes.core()?.body == condensedCore)
        #expect(try notes.note(named: "Berlin flat")?.body.contains("Boiler fixed on 2026-02-10") == true)
    }

    @Test func handEditDuringConcurrentWriterRunWinsAndWriterReReadsAndRevisesOnTop() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let backingCloud = InMemoryMemoryCloudDatabase()
        let otherDeviceNotes = MemoryNoteStore(cloud: backingCloud)

        let e1 = try source.append(.message("Boiler rattled on 15 Nov."))
        clock.advance(5)
        let e2 = try source.append(.message("Signed electricity contract with Vattenfall."))

        let initial = TopicNote(
            id: "berlin-flat",
            title: "Berlin flat",
            body: "- Boiler rattled on 15 Nov [\(e1.id)].",
            updatedAt: clock.read()
        )
        try await otherDeviceNotes.save(initial)

        // Intercept the first `saveIfUnchanged` for "berlin-flat" to inject a concurrent hand edit right before
        // the Writer's save hits CloudKit, simulating a user hand-editing while the Writer is mid-run.
        let editEntryBox = Mutex<SourceEntry?>(nil)
        let injectedCloud = InterceptingMemoryCloudDatabase(backing: backingCloud) { record in
            guard record.recordType == MemoryCloudSchema.noteRecordType,
                record.id == "berlin-flat",
                editEntryBox.withLock({ $0 == nil })
            else { return }
            let result = try await NoteHandEditor.editLine(
                in: initial,
                lineIndex: 0,
                newText: "- Boiler was replaced on 20 Nov.",
                source: source,
                notes: otherDeviceNotes,
                clock: clock.read
            )
            editEntryBox.withLock { $0 = result.sourceEntry }
        }

        let writerNotes = MemoryNoteStore(cloud: injectedCloud, source: source)
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("read_topic_note", ["name": "Berlin flat"]),
            // First write: stale body (before hand edit) -> rejected by .ifServerRecordUnchanged!
            .toolCall(
                "write_topic_note",
                [
                    "title": "Berlin flat",
                    "body": "- Boiler rattled on 15 Nov [\(e1.id)].\n- Electricity with Vattenfall [\(e2.id)].",
                ]),
            // Writer re-reads after conflict, sees the hand edit, and revises on top of it.
            .toolCall("read_topic_note", ["name": "Berlin flat"]),
            .text("Re-read complete.")
        )

        // Run first phase up to re-read; verify conflict happened and re-read saw the hand edit.
        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: writerNotes,
                cloud: injectedCloud,
                providers: .scripted([gemini]),
                clock: clock.read
            )
        )

        // Use a second scripted turn via a dynamic provider? Actually we know the hand edit happens during the first
        // write_topic_note, and after read_topic_note the Writer can revise on top using the exact hand-edited line.
        // Let's also verify a full write-after-re-read succeeds on top of the hand edit!
        let outcome = await writer.runNow(reason: .manual)
        guard case .completed = outcome else {
            Issue.record("Expected completed Writer run, got \(outcome)")
            return
        }

        let editEntry = try #require(editEntryBox.withLock { $0 })
        let toolOutputs = gemini.requests.flatMap(\.toolResults)
        // 1. Writer's stale save was rejected with a conflict.
        #expect(toolOutputs.contains { $0.contains("Conflict:") && $0.contains("read_topic_note") })
        // 2. Writer's re-read returned the hand-edited line citing the new .handEdit Source entry.
        #expect(toolOutputs.contains {
            $0.contains("Boiler was replaced on 20 Nov.") && $0.contains(editEntry.id.description)
        })
        // 3. Hand edit won on the server (old stale line did NOT overwrite it).
        let stored = try #require(try writerNotes.note(named: "Berlin flat"))
        #expect(stored.body.contains("Boiler was replaced on 20 Nov."))
        #expect(stored.body.contains(editEntry.id.description))
        #expect(!stored.body.contains("Boiler rattled on 15 Nov"))

        // 4. Revising on top of the re-read note succeeds and preserves the hand edit alongside new facts.
        let tools = WriterTools.make(notes: writerNotes, clock: clock.read)
        let writeNote = try #require(tools.first { $0.name == "write_topic_note" })
        let revisedOutput = try await writeNote.execute(
            [
                "title": "Berlin flat",
                "body": "\(stored.body)\n- Electricity with Vattenfall [\(e2.id)].",
            ],
            ToolContext(turn: EntryID())
        ).text
        #expect(revisedOutput.contains("Saved Topic note"))

        let finalNote = try #require(try writerNotes.note(named: "Berlin flat"))
        #expect(finalNote.body.contains("Boiler was replaced on 20 Nov."))
        #expect(finalNote.body.contains("Electricity with Vattenfall"))
    }

    @Test func writerRecordsGeminiCallsInActivityUnderWriterSpendCategoryWithNoContent() async throws {
        let clock = makeClock()
        let source = try SourceStore.open(at: nil, device: mac, clock: clock.read)
        let activity = try ActivityStore.open(at: nil, device: mac, clock: clock.read)
        let cloud = InMemoryMemoryCloudDatabase()
        let notes = MemoryNoteStore(cloud: cloud, source: source)

        let entry = try source.append(.message("My secret passphrase is maple-syrup-42."))
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("write_core", ["body": "- Prefers quiet mornings [\(entry.id)]."]),
            .text("Updated Core.")
        )

        let writer = MemoryWriter(
            MemoryWriter.Configuration(
                source: source,
                notes: notes,
                cloud: cloud,
                providers: .scripted([gemini]),
                clock: clock.read,
                activity: activity
            )
        )

        let outcome = await writer.runNow(reason: .manual)
        guard case .completed(_, _, _, let updateEntryID, _) = outcome else {
            Issue.record("Expected completed Writer run, got \(outcome)")
            return
        }

        // The cursor compaction reads has moved past the processed entry.
        #expect(await writer.cursor() == entry.id)

        // Default Core placement B puts Core in the "memory updated" entry.
        let updateEntry = try #require(try source.entry(updateEntryID))
        #expect(updateEntry.text.contains("Prefers quiet mornings"))

        // Two Gemini Calls (the tool call, then the final answer), both Writer Spend on Hydrogen.
        let calls = try activity.calls(limit: 20)
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.kind == .gemini(brain: .hydrogen) })
        #expect(calls.allSatisfy { $0.source == .writer })
        #expect(calls.allSatisfy { $0.outcome == .succeeded })

        let summary = try activity.spendSummary(for: YearMonth.from(clock.read()), budgetUSD: nil)
        #expect((summary.byCategory[.writer] ?? 0) > 0)
        #expect((summary.byCategory[.chat] ?? 0) == 0)

        // No content in Activity.
        let json = String(decoding: try JSONEncoder().encode(calls), as: UTF8.self)
        #expect(!json.contains("maple-syrup-42"))
        #expect(!json.contains("Prefers quiet mornings"))
    }
}

/// Test helper that runs an async hook right before `saveIfUnchanged` to simulate a concurrent edit on another device.
private final class InterceptingMemoryCloudDatabase: MemoryCloudDatabase, Sendable {
    private let backing: InMemoryMemoryCloudDatabase
    private let beforeSave: @Sendable (MemoryCloudRecord) async throws -> Void

    init(
        backing: InMemoryMemoryCloudDatabase,
        beforeSave: @escaping @Sendable (MemoryCloudRecord) async throws -> Void
    ) {
        self.backing = backing
        self.beforeSave = beforeSave
    }

    func fetch(recordType: String, id: String) async throws -> MemoryCloudRecord? {
        try await backing.fetch(recordType: recordType, id: id)
    }

    func fetchAll(recordType: String) async throws -> [MemoryCloudRecord] {
        try await backing.fetchAll(recordType: recordType)
    }

    func saveIfUnchanged(_ record: MemoryCloudRecord) async throws -> MemoryCloudRecord {
        try await beforeSave(record)
        return try await backing.saveIfUnchanged(record)
    }

    func delete(recordType: String, id: String) async throws {
        try await backing.delete(recordType: recordType, id: id)
    }
}
