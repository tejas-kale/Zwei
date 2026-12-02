import SwiftUI
import ZweiDomain
import ZweiMemory

/// A Forget waiting for its preview sheet: where it started. Identifiable so views can present it with `.sheet(item:)`.
struct ForgetRequest: Identifiable, Hashable {
    let target: ForgetTarget
    let id = UUID()
}

/// The Forget preview (§2.10, §8): every Source entry redacted and every line removed, grouped by note, a warning
/// when other notes are affected, and that it can't be undone. Shared by the Chat's action row and the Library.
struct ForgetPreviewView: View {
    let request: ForgetRequest
    /// Called after a confirmed Forget finishes.
    var onForgotten: () -> Void = {}

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var preview: ForgetPreview?
    @State private var isForgetting = false

    var body: some View {
        NavigationStack {
            Group {
                if let preview {
                    content(preview)
                } else {
                    ContentUnavailableView("Nothing to forget", systemImage: "eye.slash")
                }
            }
            .navigationTitle("Forget")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Forget", role: .destructive) {
                        guard let preview else { return }
                        isForgetting = true
                        Task {
                            await model.confirmForget(preview)
                            isForgetting = false
                            onForgotten()
                            dismiss()
                        }
                    }
                    .disabled(preview == nil || isForgetting || isEmpty(preview))
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 420)
        #endif
        .onAppear { preview = model.forgetPreview(for: request.target) }
    }

    private func isEmpty(_ preview: ForgetPreview?) -> Bool {
        guard let preview else { return true }
        return preview.redactions.isEmpty && preview.notes.isEmpty
    }

    @ViewBuilder
    private func content(_ preview: ForgetPreview) -> some View {
        List {
            Section {
                Label(preview.warning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(preview.affectsOtherNotes ? .orange : .secondary)
                    .font(.callout)
            }

            Section("Redacted from the Chat (\(preview.redactions.count))") {
                if preview.redactions.isEmpty {
                    Text("No messages").foregroundStyle(.secondary)
                }
                ForEach(preview.redactions) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.label(for: entry))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(Self.summary(of: entry))
                            .lineLimit(3)
                    }
                }
                if !preview.items.isEmpty {
                    Text("Every stored version of \(preview.items.count == 1 ? "this item" : "these \(preview.items.count) items") is wiped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(preview.notes) { change in
                Section {
                    ForEach(Array(change.removedLines.enumerated()), id: \.offset) { _, line in
                        Text(line).strikethrough()
                    }
                } header: {
                    Text(change.title)
                } footer: {
                    if change.disappears {
                        Text("This note is left empty and disappears.")
                    } else if change.isCore {
                        Text("Core stays, even if left empty.")
                    }
                }
            }
        }
    }

    private static func label(for entry: SourceEntry) -> String {
        let time = entry.writtenAt.formatted(date: .abbreviated, time: .shortened)
        let who =
            switch entry.kind {
            case .message: "You"
            case .reply: "Zwei"
            case .handEdit: "Your edit"
            case .item: "Item"
            case .toolCall: "Tool call"
            case .post: entry.workflowName ?? "Post"
            case .reaction: "Reaction"
            default: entry.kind.rawValue
            }
        return "\(who) · \(time)"
    }

    private static func summary(of entry: SourceEntry) -> String {
        if let item = entry.item { return item.title }
        if let call = entry.toolCall { return call.toolName }
        return entry.text.isEmpty ? "(no text)" : entry.text
    }
}

/// The dated marker Forget leaves in the Chat (§2.11).
struct ForgottenMarkerRow: View {
    let entry: SourceEntry

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye.slash")
            Text("Forgotten on \(entry.writtenAt.formatted(date: .long, time: .omitted))")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}
