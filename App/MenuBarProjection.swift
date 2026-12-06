#if os(macOS)
import Foundation
import ZweiDomain

struct MenuBarProjection {
    struct NeedsYouItem: Identifiable, Equatable {
        enum Kind: String {
            case proposal = "Proposal"
            case post = "Post"
        }

        let kind: Kind
        let title: String
        let date: Date
        let entryID: EntryID

        var id: EntryID { entryID }

        init(_ entry: SourceEntry) {
            kind = entry.kind == .proposal ? .proposal : .post
            date = entry.writtenAt
            entryID = entry.id

            var line = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 1, whereSeparator: \.isNewline).first.map(String.init) ?? ""
            if kind == .proposal {
                // Generated Proposal text already starts with a kind label.
                line = line.replacingOccurrences(
                    of: #"^Proposal(?: \(\d+ writes\))?:\s*"#, with: "", options: .regularExpression)
            }
            line = line.trimmingCharacters(in: .whitespaces)
            title = line.count > 56 ? String(line.prefix(55)) + "…" : line
        }

        func label(at now: Date) -> String {
            let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
            let age = switch minutes {
            case 0..<60: "\(minutes)m"
            case 60..<1440: "\(minutes / 60)h"
            default: "\(minutes / 1440)d"
            }
            return "\(kind.rawValue): \(title) · \(age)"
        }
    }

    struct NeedsYou {
        let items: [NeedsYouItem]
        var visibleItems: ArraySlice<NeedsYouItem> { items.prefix(5) }
        var moreCount: Int { items.count - visibleItems.count }

        init(posts: [SourceEntry], openProposals: [SourceEntry]) {
            items = (posts + openProposals)
                .sorted { SourceEntry.ordered($1, before: $0) }
                .map(NeedsYouItem.init)
        }
    }

    struct RunPost {
        let entry: SourceEntry
        let isUnacknowledged: Bool

        /// The newest Run Post for each Workflow, including successful and acknowledged Posts.
        static func latestByWorkflow(in timeline: ChatTimeline) -> [String: RunPost] {
            var latest: [String: RunPost] = [:]
            for entry in timeline.entries.reversed() where entry.kind == .post {
                guard let id = entry.post?.workflowID, latest[id] == nil else { continue }
                latest[id] = RunPost(entry: entry, isUnacknowledged: timeline.isUnacknowledgedPost(entry))
            }
            return latest
        }
    }

    enum WorkflowActivity: Equatable {
        case running(name: String)
        case failed(name: String, entryID: EntryID)
        case next(name: String, date: Date)
        case watching(count: Int)
    }

    static func workflowActivity(
        workflows: [Workflow], runs: [WorkflowRunStatus], latestRunPosts: [String: RunPost],
        now: Date, calendar: Calendar = .current, hasNewerRun: (SourceEntry) -> Bool
    ) -> WorkflowActivity? {
        if let running = runs.last(where: { $0.phase == .running }) {
            return .running(name: running.name)
        }
        let latest = workflows.compactMap { latestRunPosts[$0.id] }
            .max { SourceEntry.ordered($0.entry, before: $1.entry) }
        if let latest, latest.isUnacknowledged, latest.entry.post?.isFailure == true,
           !hasNewerRun(latest.entry), let workflow = workflows.first(where: { $0.id == latest.entry.post?.workflowID }) {
            return .failed(name: workflow.name, entryID: latest.entry.id)
        }

        let active = workflows.filter { !$0.isPaused }
        let upcoming = active.compactMap { workflow -> (name: String, date: Date)? in
            guard let date = workflow.schedule?.nextDue(after: now, calendar: calendar) else { return nil }
            return (workflow.name, date)
        }.min { $0.date < $1.date }
        if let upcoming {
            return .next(name: upcoming.name, date: upcoming.date)
        }
        let watches = active.filter { $0.watch != nil }.count
        return watches > 0 ? .watching(count: watches) : nil
    }
}
#endif
