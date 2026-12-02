import Foundation
import ZweiDomain
import ZweiSource

/// Builds the Reader's memory recall ``ChatTool``s over ``SourceStore`` and ``NoteStore``.
///
/// The four tools are strictly read-only:
/// - `search_source`: FTS5 (BM25) search over Source, returning entry ids and snippets.
/// - `regex_source`: GrepMem-style regular expression search over Source, returning entry ids and snippets.
/// - `read_topic_note`: reads a Topic note (or Core) by title or id.
/// - `follow_links`: follows `[[Note]]` links, backlinks and Source entry citations from a note or entry id.
public enum ReaderTools {
    /// System-prompt guidance included when the Reader's recall tools are registered.
    public static let guidance =
        "Use search_source (FTS5 BM25) and regex_source to recall past messages and replies from Source when Core, Recent and the current Chat window are not enough. Use read_topic_note and follow_links to inspect Topic notes and their citations."

    /// Returns the four read-only Reader recall tools.
    public static func make(source: SourceStore, notes: any NoteStore = EmptyNoteStore()) -> [ChatTool] {
        [
            ChatTool(
                name: "search_source",
                description:
                    "Search past Chat entries in Source using FTS5 full-text search ranked by BM25. Returns entry ids, timestamps and snippets.",
                parameters: [
                    "query": "Words or FTS5 query to search in Source (e.g. 'boiler', 'boiler OR heating', '\"boiler noise\"')"
                ]
            ) { arguments in
                let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else { return "Please provide a non-empty search query." }
                do {
                    let hits = try SourceRecall.search(query, in: source, limit: 15)
                    return formatHits(hits, emptyMessage: "No matching Source entries found.")
                } catch {
                    return "Source search error: \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "regex_source",
                description:
                    "Search past Chat entries in Source using a regular expression (GrepMem style, case-insensitive by default; use (?-i) for case-sensitive). Returns entry ids, timestamps and snippets.",
                parameters: [
                    "pattern": "Regular expression pattern to match against Source entry text"
                ]
            ) { arguments in
                let pattern = (arguments["pattern"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pattern.isEmpty else { return "Please provide a non-empty regular expression pattern." }
                do {
                    let hits = try SourceRecall.regexSearch(pattern, in: source, limit: 15)
                    return formatHits(hits, emptyMessage: "No Source entries matched the pattern.")
                } catch {
                    return "Regex search error: \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "read_topic_note",
                description:
                    "Read a Topic note (or Core) in full by its title or id.",
                parameters: [
                    "name": "Title or id of the Topic note to read (e.g. 'Core' or 'Berlin flat')"
                ]
            ) { arguments in
                let name = (arguments["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return "Please provide the title or id of a Topic note." }
                do {
                    guard let note = try notes.note(named: name) else {
                        return "No Topic note found named '\(name)'."
                    }
                    return formatNote(note)
                } catch {
                    return "Could not read Topic note: \(error.localizedDescription)"
                }
            },
            ChatTool(
                name: "follow_links",
                description:
                    "Follow Links from a Topic note (outgoing [[Note]] links, incoming backlinks and cited Source entries) or from a Source entry UUID (notes citing that entry).",
                parameters: [
                    "target": "Topic note title or id, or a Source entry UUID"
                ]
            ) { arguments in
                let target = (arguments["target"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty else { return "Please provide a Topic note title/id or a Source entry UUID." }
                do {
                    let links = try LinksView.rebuild(from: notes)
                    if let uuid = UUID(uuidString: target) {
                        let entryID = EntryID(uuid)
                        let citing = links.notesCiting(entryID)
                        guard !citing.isEmpty else {
                            return "No links found for Source entry \(entryID.description)."
                        }
                        return "Source entry \(entryID.description) is cited by:\n"
                            + citing.map { "- \($0)" }.joined(separator: "\n")
                    }
                    guard let noteLinks = links.links(forNote: target),
                        !noteLinks.outgoing.isEmpty || !noteLinks.incoming.isEmpty || !noteLinks.citedEntries.isEmpty
                    else {
                        return "No links found for '\(target)'."
                    }
                    return formatNoteLinks(noteLinks, source: source)
                } catch {
                    return "Could not follow links: \(error.localizedDescription)"
                }
            },
        ]
    }

    private static func formatHits(_ hits: [SourceSearchHit], emptyMessage: String) -> String {
        guard !hits.isEmpty else { return emptyMessage }
        return hits.map { hit in
            let timestamp = SourceRecall.formatTimestamp(hit.entry.writtenAt)
            return "- [\(hit.entry.id.description)] (\(timestamp), \(hit.entry.kind.rawValue)): \(hit.snippet)"
        }.joined(separator: "\n")
    }

    private static func formatNote(_ note: TopicNote) -> String {
        let timestamp = SourceRecall.formatTimestamp(note.updatedAt)
        return "# \(note.title)\nUpdated: \(timestamp)\n\n\(note.body)"
    }

    private static func formatNoteLinks(_ noteLinks: LinksView.NoteLinks, source: SourceStore) -> String {
        var sections: [String] = ["Links for \(noteLinks.title):"]
        if !noteLinks.outgoing.isEmpty {
            sections.append("Outgoing links:\n" + noteLinks.outgoing.map { "- [[\($0)]]" }.joined(separator: "\n"))
        }
        if !noteLinks.incoming.isEmpty {
            sections.append("Backlinks:\n" + noteLinks.incoming.map { "- [[\($0)]]" }.joined(separator: "\n"))
        }
        if !noteLinks.citedEntries.isEmpty {
            let lines = noteLinks.citedEntries.map { id -> String in
                if let entry = try? source.entry(id) {
                    let snippet = SourceRecall.trimSnippet(entry.text, limit: 160)
                    return "- [\(id.description)] (\(SourceRecall.formatTimestamp(entry.writtenAt))): \(snippet)"
                }
                return "- [\(id.description)]"
            }
            sections.append("Cited Source entries:\n" + lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }
}
