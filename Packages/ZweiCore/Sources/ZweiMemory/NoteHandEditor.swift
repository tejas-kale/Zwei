import Foundation
import ZweiDomain
import ZweiSource

/// The result of hand-editing one line of a Topic note or Core.
public struct HandEditResult: Hashable, Sendable {
    /// The updated Topic note (or Core) saved to ``MemoryNoteStore``.
    public let note: TopicNote
    /// The new `.handEdit` Source entry ("Your edit") that replaced the line's previous citations.
    public let sourceEntry: SourceEntry
    /// The 0-based line index that was edited.
    public let lineIndex: Int

    public init(note: TopicNote, sourceEntry: SourceEntry, lineIndex: Int) {
        self.note = note
        self.sourceEntry = sourceEntry
        self.lineIndex = lineIndex
    }
}

/// Applies a user's hand edit to a single line of a Topic note or Core (§2.9).
///
/// Each saved edit becomes a `.handEdit` Source entry ("Your edit"), and the edited line's previous citations are
/// replaced by that entry's UUID (displayed as `✎`). Forgetting the original message no longer removes the edited
/// line; forgetting the line redacts the hand-edit entry.
public enum NoteHandEditor {
    /// Edits line `lineIndex` of `note` with `newText`, appends a `.handEdit` Source entry, replaces that line's
    /// citations with the new entry's UUID, and saves the note to `notes`.
    ///
    /// When a concurrent Writer save races with this hand edit, the hand edit wins.
    @discardableResult
    public static func editLine(
        in note: TopicNote,
        lineIndex: Int,
        newText: String,
        source: SourceStore,
        notes: MemoryNoteStore,
        clock: @Sendable () -> Date = { Date() }
    ) async throws -> HandEditResult {
        var lines = note.body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        guard lines.indices.contains(lineIndex) else {
            throw MemoryStoreError.invalidLineIndex(lineIndex)
        }

        let cleanedText = NoteDocument.strippingCitations(from: newText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            throw MemoryStoreError.emptyLineEdit
        }

        // Pre-validate Core's 2,000-character limit using a placeholder UUID before writing anything to Source.
        if note.isCore {
            let previewLine = "\(cleanedText) [\(EntryID().description)]"
            var previewLines = lines
            previewLines[lineIndex] = previewLine
            let previewBody = previewLines.joined(separator: "\n")
            if previewBody.count > TopicNote.coreCharacterLimit {
                throw MemoryStoreError.coreExceedsLimit(
                    count: previewBody.count, limit: TopicNote.coreCharacterLimit)
            }
        }

        // Append the hand edit to Source ("Your edit").
        let editEntry = try source.append(.handEdit(cleanedText))
        let originalRawLine = lines[lineIndex]
        let editedRawLine = "\(cleanedText) [\(editEntry.id.description)]"
        lines[lineIndex] = editedRawLine

        let updatedNote = TopicNote(
            id: note.id,
            title: note.title,
            body: lines.joined(separator: "\n"),
            updatedAt: clock(),
            isCore: note.isCore
        )

        // Save with a hand-edit-wins merge closure in case a Writer save landed just before us.
        let saved = try await notes.save(updatedNote) { server, incoming in
            Self.mergeHandEditOntoServer(
                server: server,
                incoming: incoming,
                lineIndex: lineIndex,
                originalRawLine: originalRawLine,
                editedRawLine: editedRawLine
            )
        }

        return HandEditResult(note: saved, sourceEntry: editEntry, lineIndex: lineIndex)
    }

    /// Merges a hand edit onto a newer server version so the hand edit always wins.
    private static func mergeHandEditOntoServer(
        server: TopicNote,
        incoming: TopicNote,
        lineIndex: Int,
        originalRawLine: String,
        editedRawLine: String
    ) -> TopicNote {
        var serverLines = server.body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        if let matchIndex = serverLines.firstIndex(of: originalRawLine) {
            serverLines[matchIndex] = editedRawLine
        } else if serverLines.indices.contains(lineIndex) {
            serverLines[lineIndex] = editedRawLine
        } else {
            serverLines.append(editedRawLine)
        }

        var mergedBody = serverLines.joined(separator: "\n")
        if server.isCore || incoming.isCore, mergedBody.count > TopicNote.coreCharacterLimit {
            mergedBody = String(mergedBody.prefix(TopicNote.coreCharacterLimit))
        }

        return TopicNote(
            id: server.id,
            title: server.isCore ? TopicNote.coreTitle : server.title,
            body: mergedBody,
            updatedAt: max(server.updatedAt, incoming.updatedAt),
            isCore: server.isCore || incoming.isCore
        )
    }
}
