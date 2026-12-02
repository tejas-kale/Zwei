import Foundation
import ZweiDomain
import ZweiSource

/// Settings' Workflow actions. Each explicit save is a confirmed Source revision, so changes use the same fold
/// and sync path as Workflows made in the Chat.
public enum WorkflowManagement {
    public enum Failure: Error, LocalizedError {
        case missingWorkflow
        case emptyNameOrPrompt

        public var errorDescription: String? {
            switch self {
            case .missingWorkflow: "This Workflow was deleted on another device."
            case .emptyNameOrPrompt: "Give the Workflow a name and a prompt."
            }
        }
    }

    public static func save(_ workflow: Workflow, in source: SourceStore) throws {
        guard !workflow.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !workflow.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.emptyNameOrPrompt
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
