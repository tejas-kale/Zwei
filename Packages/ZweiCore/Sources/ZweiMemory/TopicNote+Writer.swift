import Foundation
import ZweiDomain

extension TopicNote {
    /// Stable identifier for Core.
    public static let coreID = "core"
    /// Display title for Core.
    public static let coreTitle = "Core"
    /// Hard character limit for Core's Markdown body.
    public static let coreCharacterLimit = 2_000

    /// Produces a stable slug identifier from a Topic note title (e.g. `"Berlin flat"` -> `"berlin-flat"`).
    public static func makeID(from title: String) -> String {
        let folded = title
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_GB"))
            .lowercased()
        var slug = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !slug.isEmpty {
                slug.append("-")
                lastWasDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? UUID().uuidString.lowercased() : slug
    }

    /// Removes every line in `body` that cites any Source entry in `redactedIDs`.
    public static func droppingLinesCiting(_ redactedIDs: Set<EntryID>, in body: String) -> String {
        guard !redactedIDs.isEmpty else { return body }
        let lines = body.components(separatedBy: .newlines)
        let kept = lines.filter { line in
            let cited = LinksView.extractCitedEntryIDs(from: line)
            return cited.allSatisfy { !redactedIDs.contains($0) }
        }
        return kept.joined(separator: "\n")
    }

    /// Merges an incoming Writer revision onto a newer `server` version after a CloudKit `serverRecordChanged`
    /// conflict. Server lines (including hand edits) always win and stay first; genuinely new lines from `incoming`
    /// are appended, and Core's 2,000-character limit is enforced.
    public static func mergeConflict(server: TopicNote, incoming: TopicNote) -> TopicNote {
        let isCore = server.isCore || incoming.isCore
        let title = isCore ? Self.coreTitle : (server.title.isEmpty ? incoming.title : server.title)

        let serverLines = server.body.components(separatedBy: .newlines)
        let serverNormalised = Set(
            serverLines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let additions = incoming.body.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            return !serverNormalised.contains(trimmed.lowercased())
        }

        var mergedLines = serverLines
        if !additions.isEmpty {
            if let last = mergedLines.last, !last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                mergedLines.append(contentsOf: additions)
            } else if mergedLines.isEmpty || (mergedLines.count == 1 && mergedLines[0].isEmpty) {
                mergedLines = additions
            } else {
                mergedLines.append(contentsOf: additions)
            }
        }

        var body = mergedLines.joined(separator: "\n")
        if isCore, body.count > Self.coreCharacterLimit {
            // Keep server content intact; drop incoming additions from the end until within limit.
            var trimmedLines = serverLines
            for line in additions {
                let candidate = (trimmedLines + [line]).joined(separator: "\n")
                if candidate.count <= Self.coreCharacterLimit {
                    trimmedLines.append(line)
                }
            }
            body = trimmedLines.joined(separator: "\n")
            if body.count > Self.coreCharacterLimit {
                body = String(body.prefix(Self.coreCharacterLimit))
            }
        }

        return TopicNote(
            id: server.id,
            title: title,
            body: body,
            updatedAt: max(server.updatedAt, incoming.updatedAt),
            isCore: isCore
        )
    }
}
