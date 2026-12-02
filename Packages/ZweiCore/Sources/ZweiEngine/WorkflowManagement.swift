import Foundation
import ZweiDomain
import ZweiSource

/// Settings' Workflow actions. Each explicit save is a confirmed Source revision, so changes use the same fold
/// and sync path as Workflows made in the Chat.
public enum WorkflowManagement {
    public struct RecentRun: Identifiable, Hashable, Sendable {
        public let id: String
        public let date: Date
        public let post: SourceEntry?
        public let calls: [ActivityCall]

        public var status: String {
            if let post { return post.post?.isFailure == true ? "Run failed" : "Posted" }
            return calls.contains { $0.outcome.isFailure } ? "Call failed · no Post" : "No Post"
        }
    }

    /// Includes Runs that made no Post, using Activity while its Calls are retained (90 days). A successful Call
    /// alone does not establish that the Run finished, so an absent Post is described without guessing its outcome.
    public static func recentRuns(
        id: String, in source: SourceStore, activity: ActivityStore?, limit: Int = 10
    ) throws -> [RecentRun] {
        guard limit > 0 else { return [] }
        let posts = try source.entries(ofKinds: [.post]).filter { $0.post?.workflowID == id }
        let calls = try activity?.calls(matching: ActivityFilter(workflowID: id), limit: 5_000) ?? []
        let grouped = Dictionary(grouping: calls.filter { $0.reference?.runID != nil }) { $0.reference!.runID! }
        var runs: [String: RecentRun] = [:]
        for (runID, calls) in grouped {
            guard let date = calls.map(\.startedAt).min() else { continue }
            runs[runID] = RecentRun(id: runID, date: date, post: nil, calls: calls)
        }
        for post in posts {
            let runID = post.post?.runID ?? post.id.description
            runs[runID] = RecentRun(id: runID, date: post.post?.dueAt ?? post.writtenAt,
                                    post: post, calls: grouped[runID] ?? [])
        }
        return Array(runs.values.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }.prefix(limit))
    }

    public enum Failure: Error, LocalizedError {
        case missingWorkflow
        case emptyNameOrPrompt
        case previewNeeded

        public var errorDescription: String? {
            switch self {
            case .missingWorkflow: "This Workflow was deleted on another device."
            case .emptyNameOrPrompt: "Give the Workflow a name and a prompt."
            case .previewNeeded: "Preview this Watch's current filter before saving."
            }
        }
    }

    public static func save(_ workflow: Workflow, in source: SourceStore, previewedWatch: WatchSpec? = nil) throws {
        guard !workflow.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !workflow.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.emptyNameOrPrompt
        }
        let previous = try WorkflowTools.catalog(source).workflow(id: workflow.id)
        if let watch = workflow.watch, watch != previous?.watch, previewedWatch != watch {
            throw Failure.previewNeeded
        }
        try commit(WorkflowDraftPayload(workflow: workflow), in: source)
    }

    public static func setPaused(_ paused: Bool, id: String, in source: SourceStore) throws {
        var workflow = try existing(id, in: source)
        workflow.isPaused = paused
        try save(workflow, in: source)
    }

    public static func delete(id: String, in source: SourceStore) throws {
        try commit(WorkflowDraftPayload(workflow: existing(id, in: source), isDeletion: true), in: source)
    }

    private static func existing(_ id: String, in source: SourceStore) throws -> Workflow {
        guard let workflow = try WorkflowTools.catalog(source).workflow(id: id) else { throw Failure.missingWorkflow }
        return workflow
    }

    private static func commit(_ payload: WorkflowDraftPayload, in source: SourceStore) throws {
        let draft = try source.append(NewEntry(kind: .workflowDraft, text: payload.workflow.name, workflow: payload))
        try WorkflowTools.confirmDraft(draft.id, in: source)
    }
}
