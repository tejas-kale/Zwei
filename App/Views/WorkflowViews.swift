import SwiftUI
import ZweiDomain
import ZweiConnectors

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
                        if let account = watch.account { Text(account).font(.caption) }
                        if let items = payload.previewItems {
                            Text("Recent matches").font(.caption.weight(.semibold))
                            if items.isEmpty { Text("No matching Items found.").font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                Text(item.subtitle.map { "\(item.title) · \($0)" } ?? item.title).font(.caption)
                            }
                        }
                    }
                    MarkdownText(text: payload.workflow.prompt, font: .callout, lineSpacing: 3).foregroundStyle(.secondary)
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
            workflow.connectors.isEmpty
            ? "No connectors" : "Reads " + workflow.connectors.map(Workflow.connectorDisplayName).joined(separator: ", ")
        let brain = workflow.pinnedBrain.map { "on \($0.displayName)" } ?? "Lite or Hydrogen"
        let account = workflow.watch == nil ? workflow.selectedGoogleAccount : nil
        return [connectors, account, brain, "runs on your Mac"].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Settings → Workflows: one line per Workflow; clicking it opens a dialog to pause, edit or delete it.
struct WorkflowsSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var openedID: String?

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
                    Button { openedID = workflow.id } label: {
                        HStack {
                            Text(workflow.name).lineLimit(1).foregroundStyle(workflow.isPaused ? .secondary : .primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(workflow.isPaused ? "Paused" : workflow.triggerSummary)
                }
            }
        } header: {
            Text("Workflows")
        } footer: {
            Text(
                "Workflows run on your Mac, which opens at login and stays in the menu bar with its window closed. Each Run ends in at most one Post in the Chat. A Run due while the Mac sleeps happens when it wakes, and its Post says it was late; your iPhone also catches up on overdue Runs when you open Zwei. Spend values in recent Runs are estimates."
            )
        }
        .sheet(item: Binding(get: { openedID.map(OpenedWorkflow.init) }, set: { openedID = $0?.id })) { opened in
            NavigationStack { WorkflowDetail(workflowID: opened.id) }
                #if os(macOS)
                .frame(minWidth: 460, idealWidth: 540, minHeight: 480, idealHeight: 620)
                #endif
        }
        #if os(macOS)
            WakeMacGuideSection()
        #endif
    }

    private struct OpenedWorkflow: Identifiable { let id: String }
}

/// The dialog for one Workflow: its trigger, its prompt as Markdown, Pause, Edit, Delete and its recent Runs.
private struct WorkflowDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workflowID: String
    @State private var isEditing = false
    @State private var isConfirmingDelete = false

    var body: some View {
        if let workflow = model.workflows.first(where: { $0.id == workflowID }) {
            Form {
                Section {
                    LabeledContent("When", value: workflow.isPaused ? "Paused" : workflow.triggerSummary)
                    if workflow.watch?.service == "gmail" || workflow.watch?.service == "calendar"
                        || workflow.connectors.contains("gmail") || workflow.connectors.contains("calendar") {
                        LabeledContent("Google account", value: workflow.selectedGoogleAccount ?? "All connected accounts")
                    }
                    if !workflow.connectors.isEmpty {
                        LabeledContent("Reads", value: workflow.connectors.map(Workflow.connectorDisplayName).joined(separator: ", "))
                    }
                }
                Section("Prompt") {
                    MarkdownText(text: workflow.prompt, font: .callout, lineSpacing: 3)
                }
                Section {
                    WorkflowRecentRuns(workflowID: workflow.id)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(workflow.name)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Menu("Actions", systemImage: "ellipsis.circle") {
                            Button(workflow.isPaused ? "Resume" : "Pause") {
                                model.setWorkflowPaused(!workflow.isPaused, id: workflow.id)
                            }
                            Button("Delete Workflow", role: .destructive) { isConfirmingDelete = true }
                        }
                        Spacer()
                        Button("Done") { dismiss() }
                            .buttonStyle(.bordered)
                        Button("Edit") { isEditing = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
                .background(.bar)
            }
            .navigationDestination(isPresented: $isEditing) { WorkflowEditor(workflow: workflow) }
            .confirmationDialog("Delete \(workflow.name)?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                Button("Delete Workflow", role: .destructive) {
                    model.deleteWorkflow(id: workflow.id)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Its earlier Posts stay in the Chat. It will make no more Runs.") }
        } else {
            Text("This Workflow was deleted.").foregroundStyle(.secondary)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct WorkflowRecentRuns: View {
    @Environment(AppModel.self) private var model
    let workflowID: String

    var body: some View {
        let _ = model.activityRevision
        let _ = model.window
        let runs = model.recentWorkflowRuns(id: workflowID)
        DisclosureGroup("Recent Runs") {
            if runs.isEmpty {
                Text("No Runs yet.").foregroundStyle(.secondary)
            }
            ForEach(runs) { run in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(run.date, format: .dateTime.day().month().hour().minute())
                        Spacer()
                        Text(run.status).foregroundStyle(run.post?.post?.isFailure == true ? .red : .secondary)
                    }
                    if let post = run.post {
                        MarkdownText(text: post.text, font: .caption, lineSpacing: 2)
                    }
                    if !run.calls.isEmpty {
                        Text("\(run.calls.count) Calls · \(SpendFormatter.estimatedUSD(run.calls.reduce(0) { $0 + $1.estimatedCostUSD }))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
            }
        }
        .font(.callout)
    }
}

private struct WorkflowEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var workflow: Workflow
    private let originalWatch: WatchSpec?
    @State private var previewedWatch: WatchSpec?
    @State private var previewItems: [ItemDraft] = []
    @State private var isPreviewing = false
    @State private var previewError: String?

    init(workflow: Workflow) {
        _workflow = State(initialValue: workflow)
        originalWatch = workflow.watch
    }

    var body: some View {
        Form {
            Section("Workflow") {
                TextField("Name", text: $workflow.name)
                TextEditor(text: $workflow.prompt).frame(minHeight: 90).accessibilityLabel("Run prompt")
                Toggle("Paused", isOn: $workflow.isPaused)
            }
            if let watch = workflow.watch {
                Section("Watch · \(Workflow.connectorDisplayName(watch.service))") {
                    TextField("Plain sentence", text: watchField(\.sentence))
                    if watch.service != "github" {
                        googleAccountPicker(selection: Binding(
                            get: { workflow.watch?.account },
                            set: {
                                workflow.watch?.account = $0
                                previewError = nil
                            }
                        ))
                    }
                    TextField("Service filter", text: watchField(\.filter))
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    Button(isPreviewing ? "Previewing…" : "Preview matching Items") {
                        Task { await preview() }
                    }.disabled(isPreviewing)
                    if let previewError { Text(previewError).foregroundStyle(.red).font(.callout) }
                    if previewedWatch == workflow.watch {
                        if previewItems.isEmpty {
                            Text("No recent matches. This filter can still match future Items.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        ForEach(Array(previewItems.enumerated()), id: \.offset) { _, item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.callout)
                                if let subtitle = item.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                                if !item.preview.isEmpty { Text(item.preview).font(.caption).lineLimit(3) }
                            }
                        }
                    } else {
                        Text("Preview the current filter before saving a change.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if workflow.schedule != nil {
            Section("Schedule") {
                Stepper("Hour: \(workflow.schedule?.hour ?? 8)", value: schedule.hour, in: 0...23)
                Stepper("Minute: \(workflow.schedule?.minute ?? 0)", value: schedule.minute, in: 0...59)
                ForEach(WorkflowSchedule.Weekday.allCases, id: \.self) { day in
                    Toggle(dayName(day), isOn: Binding(get: {
                        schedule.wrappedValue.weekdays?.contains(day) ?? true
                    }, set: { enabled in
                        var days = schedule.wrappedValue.weekdays ?? Set(WorkflowSchedule.Weekday.allCases)
                        if enabled { days.insert(day) } else { days.remove(day) }
                        // Keep at least one selected day; an empty set means daily in the stored model.
                        if !days.isEmpty { schedule.wrappedValue.weekdays = days.count == 7 ? nil : days }
                    }))
                }
            }
            }
            Section("Reads") {
                ForEach(Workflow.connectorServices, id: \.self) { service in
                    Toggle(Workflow.connectorDisplayName(service),
                        isOn: Binding(get: { workflow.connectors.contains(service) }, set: { enabled in
                            workflow.connectors.removeAll { $0 == service }
                            if enabled { workflow.connectors.append(service) }
                        }))
                }
                if workflow.schedule != nil,
                    workflow.connectors.contains("gmail") || workflow.connectors.contains("calendar") {
                    googleAccountPicker(selection: $workflow.googleAccount)
                }
                Picker("Brain", selection: $workflow.pinnedBrain) {
                    Text("Auto · Lite or Hydrogen").tag(Brain?.none)
                    ForEach(Brain.geminiBrains, id: \.self) { brain in Text(brain.displayName).tag(Optional(brain)) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Edit Workflow")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if model.saveWorkflow(workflow, previewedWatch: previewedWatch) { dismiss() }
                }
                    .disabled(workflow.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || workflow.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || isPreviewing
                        || (workflow.watch != originalWatch && workflow.watch != previewedWatch))
            }
        }
    }

    private func googleAccountPicker(selection: Binding<String?>) -> some View {
        let emails = model.googleConnections.compactMap(\.email)
        return Picker("Google account", selection: selection) {
            Text("All connected accounts").tag(nil as String?)
            ForEach(emails, id: \.self) { email in
                Text(email).tag(Optional(email))
            }
            if let account = selection.wrappedValue, !emails.contains(account) {
                Text(account).tag(Optional(account))
            }
        }
    }

    private func watchField(_ keyPath: WritableKeyPath<WatchSpec, String>) -> Binding<String> {
        Binding(get: { workflow.watch?[keyPath: keyPath] ?? "" }, set: { value in
            guard var watch = workflow.watch else { return }
            watch[keyPath: keyPath] = value
            workflow.watch = watch
            previewError = nil
        })
    }

    private func preview() async {
        guard let watch = workflow.watch else { return }
        isPreviewing = true
        previewError = nil
        previewedWatch = nil
        defer { isPreviewing = false }
        do {
            let items = try await model.previewWatch(watch, workflowID: workflow.id)
            guard workflow.watch == watch else { return }
            previewItems = items
            previewedWatch = watch
        } catch { previewError = error.localizedDescription }
    }

    private var schedule: Binding<WorkflowSchedule> {
        Binding(get: { workflow.schedule ?? WorkflowSchedule(hour: 8, minute: 0) },
                set: { workflow.schedule = $0 })
    }

    private func dayName(_ day: WorkflowSchedule.Weekday) -> String {
        Calendar.current.weekdaySymbols[day.rawValue - 1]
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
