import SwiftUI
import ZweiDomain
import ZweiEngine

/// A Workflow Zwei drafted in the Chat (§5.2): what it will do and when, with Confirm until confirmed.
struct WorkflowDraftCard: View {
    let entry: SourceEntry
    let isConfirmed: Bool
    let onConfirm: () -> Void

    var body: some View {
        if let payload = entry.workflow {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: payload.isDeletion ? "trash" : "clock.arrow.circlepath")
                    Text(payload.isDeletion ? "Delete Workflow" : "Workflow").font(.caption.weight(.semibold))
                    Spacer()
                    if isConfirmed {
                        Label("Confirmed", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(ZweiTheme.accent)
                Text(payload.workflow.name).font(.headline)
                Text(payload.workflow.schedule.summary).font(.subheadline)
                if !payload.isDeletion {
                    Text(payload.workflow.prompt).font(.callout).foregroundStyle(.secondary)
                    Text(details(payload.workflow)).font(.caption).foregroundStyle(.secondary)
                }
                if !isConfirmed {
                    Button(payload.isDeletion ? "Confirm deletion" : "Confirm", action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ZweiTheme.borderStrong, lineWidth: 1))
        }
    }

    private func details(_ workflow: Workflow) -> String {
        let connectors =
            workflow.connectors.isEmpty ? "No connectors" : "Reads " + workflow.connectors.joined(separator: ", ")
        let brain = workflow.pinnedBrain.map { "on \($0.displayName)" } ?? "Lite or Hydrogen"
        return "\(connectors) · \(brain) · runs on your Mac"
    }
}

/// Settings → Workflows: the Mac's login-item status and the Workflows in force. The Workflows screen (#65) grows
/// here: pause, edit, delete and recent Runs.
struct WorkflowsSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            LabeledContent("Mac in the menu bar") {
                Text(model.loginItemStatus.summary)
                    .foregroundStyle(model.loginItemStatus == .requiresApproval ? .orange : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            if model.workflows.isEmpty {
                Text("No Workflows yet. Ask in the Chat, for example “a morning brief at 8 on weekdays”.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.workflows) { workflow in
                    LabeledContent(workflow.name) {
                        Text(workflow.isPaused ? "Paused" : workflow.schedule.summary).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Workflows")
        } footer: {
            Text(
                "Workflows run on your Mac, which opens at login and stays in the menu bar with its window closed. Each Run ends in at most one Post in the Chat."
            )
        }
    }
}
