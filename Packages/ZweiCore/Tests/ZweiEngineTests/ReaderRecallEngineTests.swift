import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory
import ZweiSource

@Suite struct ReaderRecallEngineTests {
    @Test func turnRunnerExposesReaderRecallToolsOverSourceAndEmptyNotes() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let boilerEntry = try source.append(.message("The boiler in the basement started rattling last month."))
        _ = try source.append(.message("Booked the dentist for Tuesday."))

        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("search_source", ["query": "boiler"]),
            .toolCall("regex_source", ["pattern": "rattling\\s+last\\s+month"]),
            .toolCall("read_topic_note", ["name": "Heating"]),
            .toolCall("follow_links", ["target": "Heating"]),
            .text("Last month you mentioned the boiler in the basement started rattling."))

        let harness = try await EngineHarness.make(providers: [gemini], source: source)
        try await harness.engine.send("What did I say about the boiler last month?")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text.contains("boiler"))

        let toolOutputs = gemini.requests.flatMap(\.toolResults)
        #expect(toolOutputs.contains { $0.contains(boilerEntry.id.description) && $0.contains("rattling") })
        #expect(toolOutputs.contains { $0.localizedCaseInsensitiveContains("no topic note") })
        #expect(toolOutputs.contains { $0.localizedCaseInsensitiveContains("no links") })
    }

    @Test func turnRunnerCanReadTopicNotesAndFollowLinksWhenNotesExist() async throws {
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let boilerEntry = try source.append(.message("Boiler pressure dropped to 0.5 bar."))
        let notes = InMemoryNoteStore(notes: [
            TopicNote(id: "core", title: "Core", body: "Lives in Berlin.", updatedAt: Date(), isCore: true),
            TopicNote(
                id: "heating", title: "Heating",
                body: "Boiler pressure dropped [\(boilerEntry.id)]. See [[Berlin flat]].",
                updatedAt: Date()),
            TopicNote(
                id: "berlin-flat", title: "Berlin flat",
                body: "Landlord handles [[Heating]] repairs.",
                updatedAt: Date()),
        ])

        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall("read_topic_note", ["name": "Heating"]),
            .toolCall("follow_links", ["target": "Heating"]),
            .text("Your Heating note records the 0.5 bar pressure drop and links to Berlin flat."))

        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(source: source, notes: notes, providers: .scripted([gemini])))
        let events = await engine.events()
        let replyTask = Task { () -> SourceEntry? in
            for await event in events {
                if case .entryAdded(let entry) = event, entry.kind == .reply { return entry }
            }
            return nil
        }
        try await engine.send("What is in my Heating note?")
        let reply = try #require(await replyTask.value)
        try await engine.close()

        #expect(reply.status == .complete)
        let toolOutputs = gemini.requests.flatMap(\.toolResults)
        #expect(toolOutputs.contains { $0.contains("Boiler pressure dropped") })
        #expect(toolOutputs.contains { $0.contains("Berlin flat") && $0.contains(boilerEntry.id.description) })
    }
}
