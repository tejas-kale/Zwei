import Foundation
import Synchronization
import ZweiDomain

/// Builds the Writer's tools for reading and revising Topic notes and Core.
///
/// Every save goes through ``MemoryNoteStore/saveStrict(_:expectedChangeTag:)`` using `.ifServerRecordUnchanged` so
/// a concurrent hand edit or Forget wins; on conflict the Writer is told to re-read and revise on top. Any lines
/// citing redacted Source entries are dropped at save, and Core's 2,000-character limit is enforced.
public enum WriterTools {
    public static let guidance = """
        You are Zwei's memory Writer. Read the new Source entries since your cursor, Core, and the list of Topic notes.
        Create or revise Topic notes and Core so Zwei remembers durable facts, preferences, commitments, projects and dates.
        Rules:
        - Every claim MUST cite at least one Source entry UUID in square brackets, e.g. [12345678-...].
        - Open any existing Topic note with read_topic_note before revising it so you preserve existing facts and hand edits.
        - If a save reports a conflict, call read_topic_note to re-read the latest version and revise on top of it, keeping all hand edits.
        - Link related Topic notes using [[Title]] wiki links.
        - Item entries (emails, events, Reminders and the like) are cited like any other entry. Write each dated fact's date as YYYY-MM-DD (an event's day, a Reminder's due or completion date) so it reaches the Timeline.
        - Core must stay at or under 2,000 characters and hold only high-value, always-needed facts.
        - Do not write Recent, Timeline or Links; code rebuilds those automatically.
        """

    public static func make(
        notes: MemoryNoteStore,
        redactedEntryIDs: @escaping @Sendable () -> Set<EntryID> = { [] },
        clock: @escaping @Sendable () -> Date = { Date() },
        requiredCoreCitation: EntryID? = nil
    ) -> [ChatTool] {
        // Snapshot the changeTags visible at the start of the Writer run so both same-device and cross-device
        // concurrent hand edits are detected on save.
        let baseChangeTags = Mutex<[String: String?]>(notes.allChangeTags())

        return [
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
                    if let existing = try notes.note(named: name) {
                        _ = try? await notes.refreshNote(id: existing.id)
                    } else {
                        _ = try? await notes.refresh()
                    }
                    guard let note = try notes.note(named: name) else {
                        return "No Topic note found named '\(name)'."
                    }
                    let latestTag = notes.changeTag(for: note.id)
                    baseChangeTags.withLock { $0[note.id] = latestTag }
                    return "# \(note.title) (id: \(note.id))\n\n\(note.body)"
                } catch {
                    return "Could not read Topic note: \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "write_topic_note",
                description:
                    "Create or revise a Topic note. Every claim must cite Source entry UUIDs. Existing hand edits win on conflict.",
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
                let expectedTag: String? = baseChangeTags.withLock { $0[id] ?? nil }

                let note = TopicNote(
                    id: id,
                    title: title,
                    body: cleanedBody,
                    updatedAt: clock(),
                    isCore: false
                )
                do {
                    let saved = try await notes.saveStrict(note, expectedChangeTag: expectedTag)
                    let newTag = notes.changeTag(for: saved.id)
                    baseChangeTags.withLock { $0[saved.id] = newTag }
                    return "Saved Topic note '\(saved.title)' (id: \(saved.id))."
                } catch MemoryStoreError.serverRecordChanged(let latest) {
                    return
                        "Conflict: '\(latest.title)' was updated concurrently (for example by a hand edit), so your save was rejected. Call read_topic_note for '\(latest.title)' to re-read the latest version and revise on top of it, preserving any hand edits."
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
                if let requiredCoreCitation, !LinksView.extractCitedEntryIDs(from: cleanedBody).contains(requiredCoreCitation) {
                    return "Core was not saved. Cite the requesting Source entry [\(requiredCoreCitation)] on the updated lines."
                }
                if cleanedBody.count > TopicNote.coreCharacterLimit {
                    return
                        "Core is \(cleanedBody.count) characters, which exceeds the \(TopicNote.coreCharacterLimit)-character limit. Condense Core to \(TopicNote.coreCharacterLimit) characters or fewer and call write_core again."
                }
                let expectedTag: String? = baseChangeTags.withLock { $0[TopicNote.coreID] ?? nil }
                let core = TopicNote(
                    id: TopicNote.coreID,
                    title: TopicNote.coreTitle,
                    body: cleanedBody,
                    updatedAt: clock(),
                    isCore: true
                )
                do {
                    let saved = try await notes.saveStrict(core, expectedChangeTag: expectedTag)
                    let newTag = notes.changeTag(for: saved.id)
                    baseChangeTags.withLock { $0[saved.id] = newTag }
                    return "Saved Core (\(saved.body.count)/\(TopicNote.coreCharacterLimit) characters)."
                } catch MemoryStoreError.serverRecordChanged {
                    return
                        "Conflict: Core was updated concurrently (for example by a hand edit), so your save was rejected. Call read_topic_note for 'Core' to re-read the latest version and revise on top of it, preserving any hand edits."
                } catch {
                    return "Could not save Core: \(error.localizedDescription)"
                }
            },
        ]
    }
}
