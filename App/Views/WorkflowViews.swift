import SwiftUI
import ZweiDomain

#if os(macOS)
    import AppKit
#endif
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
                Text(payload.workflow.triggerSummary).font(.subheadline)
                if !payload.isDeletion {
                    if let watch = payload.workflow.watch {
                        Text(watch.filter).font(.caption.monospaced()).textSelection(.enabled)
                        if let items = payload.previewItems {
                            Text("Recent matches").font(.caption.weight(.semibold))
                            if items.isEmpty { Text("No matching Items found.").font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                Text(item.subtitle.map { "\(item.title) · \($0)" } ?? item.title).font(.caption)
                            }
                        }
                    }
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
                        Text(workflow.isPaused ? "Paused" : workflow.triggerSummary).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Workflows")
        } footer: {
            Text(
                "Workflows run on your Mac, which opens at login and stays in the menu bar with its window closed. Each Run ends in at most one Post in the Chat. A Run due while the Mac sleeps happens when it wakes, and its Post says it was late; your iPhone also catches up on overdue Runs when you open Zwei."
            )
        }
        #if os(macOS)
            WakeMacGuideSection()
        #endif
    }
}

/// Settings → Workflows → "Wake Mac for Workflows" (§5.8): the `pmset repeat` command that wakes the Mac two
/// minutes before the earliest daily Run, flagged when it no longer matches the Workflows.
struct WakeMacGuideSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let guide = model.wakeMacGuide
        let status = guide.status(applied: model.appliedWakeCommand)
        Section {
            switch status {
            case .nothingToWake:
                Text("No Workflows to wake the Mac for.").foregroundStyle(.secondary)
            case .noLongerNeeded:
                Label(
                    "No Workflow needs the wake any more. Run this in Terminal to remove it:",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
                commandRow("sudo pmset repeat cancel")
                Button("I've removed it") { model.markWakeCommandApplied(nil) }
            case .notSetUp, .matches, .outdated:
                if status == .outdated {
                    Label(
                        "Your Workflows changed: the wake you set up no longer matches. Run the new command.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                } else if status == .matches {
                    Label("Set up: the Mac wakes before your earliest Run.", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                if let needed = guide.command {
                    commandRow(needed)
                    if status != .matches {
                        Button("I've run this") { model.markWakeCommandApplied(needed) }
                    }
                }
            }
        } header: {
            Text("Wake Mac for Workflows")
        } footer: {
            Text(
                "Optional. Without it, a Run due while the Mac sleeps waits for the next wake. Paste the command into Terminal and enter your Mac password there; Zwei never runs it for you."
            )
        }
    }

    private func commandRow(_ text: String) -> some View {
        HStack {
            Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            Spacer()
            #if os(macOS)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            #endif
        }
    }
}
