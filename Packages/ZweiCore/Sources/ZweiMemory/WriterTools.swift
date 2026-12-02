import Foundation
import ZweiDomain

/// Builds the Writer's tools for reading and revising Topic notes and Core.
///
/// Every save goes through ``MemoryNoteStore/save(_:merge:)`` using `.ifServerRecordUnchanged` and conflict merge,
/// strips any lines citing redacted Source entries, and enforces Core's 2,000-character limit.
public enum WriterTools {
    public static let guidance = """
        You are Zwei's memory Writer. Read the new Source entries since your cursor, Core, and the list of Topic notes.
        Create or revise Topic notes and Core so Zwei remembers durable facts, preferences, commitments, projects and dates.
        Rules:
        - Every claim MUST cite at least one Source entry UUID in square brackets, e.g. [12345678-...].
        - Open any existing Topic note with read_topic_note before revising it so you preserve existing facts and hand edits.
        - Link related Topic notes using [[Title]] wiki links.
        - Core must stay at or under 2,000 characters and hold only high-value, always-needed facts.
        - Do not write Recent, Timeline or Links; code rebuilds those automatically.
        """

    public static func make(
        notes: MemoryNoteStore,
        redactedEntryIDs: @escaping @Sendable () -> Set<EntryID> = { [] },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> [ChatTool] {
        [
            ChatTool(
                name: "read_topic_note",
                description: "Read an existing Topic note (or Core) in full by its title or id before revising it.",
                parameters: [
                    "name": "Title or id of the Topic note (e.g. 'Core' or 'Berlin flat')"
                ]
            ) { arguments in
                let name = (arguments["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return "Please provide the title or id of the note to read." }
                do {
                    guard let note = try notes.note(named: name) else {
                        return "No Topic note found named '\(name)'."
                    }
                    return "# \(note.title) (id: \(note.id))\n\n\(note.body)"
                } catch {
                    return "Could not read Topic note: \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "write_topic_note",
                description:
                    "Create or revise a Topic note. Every claim must cite Source entry UUIDs. Existing hand edits are preserved on conflict.",
                parameters: [
                    "title": "Human-readable title of the Topic note (e.g. 'Berlin flat')",
                    "body": "Full Markdown body of the Topic note, with Source entry UUID citations on every claim",
                ]
            ) { arguments in
                let title = (arguments["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let rawBody = (arguments["body"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return "Please provide a non-empty title for the Topic note." }
                guard !rawBody.isEmpty else { return "Please provide a non-empty Markdown body." }
                if title.lowercased() == TopicNote.coreID {
                    return "Use write_core to update Core."
                }

                let existing = try? notes.note(named: title)
                let id = existing?.id ?? TopicNote.makeID(from: title)
                let redacted = redactedEntryIDs()
                let cleanedBody = TopicNote.droppingLinesCiting(redacted, in: rawBody)

                let note = TopicNote(
                    id: id,
                    title: title,
                    body: cleanedBody,
                    updatedAt: clock(),
                    isCore: false
                )
                do {
                    let saved = try await notes.save(note)
                    return "Saved Topic note '\(saved.title)' (id: \(saved.id))."
                } catch {
                    return "Could not save Topic note '\(title)': \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "write_core",
                description:
                    "Create or revise Core (the size-limited Topic note always in context). Must be at most 2,000 characters; every claim must cite Source entry UUIDs.",
                parameters: [
                    "body": "Full Markdown body of Core (at most 2,000 characters)"
                ]
            ) { arguments in
                let rawBody = (arguments["body"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawBody.isEmpty else { return "Please provide a non-empty Markdown body for Core." }
                let redacted = redactedEntryIDs()
                let cleanedBody = TopicNote.droppingLinesCiting(redacted, in: rawBody)
                if cleanedBody.count > TopicNote.coreCharacterLimit {
                    return
                        "Core is \(cleanedBody.count) characters, which exceeds the \(TopicNote.coreCharacterLimit)-character limit. Condense Core to \(TopicNote.coreCharacterLimit) characters or fewer and call write_core again."
                }
                let core = TopicNote(
                    id: TopicNote.coreID,
                    title: TopicNote.coreTitle,
                    body: cleanedBody,
                    updatedAt: clock(),
                    isCore: true
                )
                do {
                    let saved = try await notes.save(core)
                    return "Saved Core (\(saved.body.count)/\(TopicNote.coreCharacterLimit) characters)."
                } catch {
                    return "Could not save Core: \(error.localizedDescription)"
                }
            },
        ]
    }
}
