import SwiftUI
import ZweiDomain

/// Renders a ``EntryKind/proposal`` card in the Chat: all Writes for a Turn, all or nothing, with Confirm, Cancel,
/// "Reply to revise", or Retry on partial failure.
struct ProposalCardView: View {
    let entry: SourceEntry
    let state: ProposalState
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRevise: () -> Void

    private var payload: ProposalPayload {
        entry.proposal ?? ProposalPayload(writes: [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: headerIcon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(headerColor)
                Text(headerTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(headerColor)
                Spacer()
                if let badge = statusBadge {
                    Text(badge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12), in: Capsule())
                }
            }

            if let staleReason = payload.staleReason, !staleReason.isEmpty {
                Text(staleReason)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(payload.writes) { write in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: serviceIcon(for: write.service))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(write.summary)
                                .font(.callout.weight(.medium))
                        }
                        if !write.details.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(write.details, id: \.self) { detail in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text("\(detail.label):")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Text(detail.value)
                                            .font(.caption2)
                                            .foregroundStyle(.primary)
                                            .lineLimit(3)
                                    }
                                }
                            }
                            .padding(.leading, 20)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            actionsRow
        }
        .padding(12)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var actionsRow: some View {
        switch state {
        case .open:
            HStack(spacing: 10) {
                Button("Confirm", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(ZweiTheme.accent)
                    .controlSize(.small)

                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Spacer()

                Button("Reply to revise", action: onRevise)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }
        case .confirmed:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Confirmed; applying Writes…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .partiallyFailed, .failed:
            HStack(spacing: 10) {
                Button("Retry remaining", systemImage: "arrow.clockwise", action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .tint(ZweiTheme.accent)
                    .controlSize(.small)
                Spacer()
            }
        case .completed, .completedElsewhere, .cancelled, .superseded:
            EmptyView()
        }
    }

    private var headerTitle: String {
        let count = payload.writes.count
        return count == 1 ? "Proposal · 1 Write" : "Proposal · \(count) Writes (all or nothing)"
    }

    private var headerIcon: String {
        switch state {
        case .open: "checkmark.shield"
        case .confirmed: "arrow.triangle.2.circlepath"
        case .completed, .completedElsewhere: "checkmark.circle.fill"
        case .partiallyFailed, .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        case .superseded: "arrow.uturn.right.circle"
        }
    }

    private var headerColor: Color {
        switch state {
        case .open, .confirmed: ZweiTheme.accent
        case .completed, .completedElsewhere: .green
        case .partiallyFailed, .failed: .orange
        case .cancelled, .superseded: .secondary
        }
    }

    private var borderColor: Color {
        switch state {
        case .open: ZweiTheme.accent.opacity(0.45)
        case .partiallyFailed, .failed: Color.orange.opacity(0.45)
        default: ZweiTheme.border
        }
    }

    private var statusBadge: String? {
        switch state {
        case .open: "Needs you"
        case .confirmed: "Confirmed"
        case .completed, .completedElsewhere: "Done"
        case .partiallyFailed: "Partial failure"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .superseded: "Revised"
        }
    }

    private var badgeColor: Color {
        switch state {
        case .open: ZweiTheme.accent
        case .confirmed: .blue
        case .completed, .completedElsewhere: .green
        case .partiallyFailed, .failed: .orange
        case .cancelled, .superseded: .secondary
        }
    }

    private func serviceIcon(for service: WriteService) -> String {
        switch service {
        case .gmail: "envelope"
        case .calendar: "calendar"
        case .github: "chevron.left.forwardslash.chevron.right"
        case .x: "bubble.left"
        case .reminders: "checklist"
        }
    }
}

/// Renders a short ``EntryKind/writeResult`` entry in the Chat: links to what changed, optional Undo within the
/// service's window, and Retry for remaining Writes on partial failure.
struct WriteResultCardView: View {
    let entry: SourceEntry
    let isUndone: (UUID) -> Bool
    let onUndo: (UUID) -> Void
    let onRetryProposal: ((EntryID) -> Void)?

    private var payload: WriteResultPayload {
        entry.writeResult ?? WriteResultPayload(results: [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(payload.results) { result in
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: result.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(result.succeeded ? .green : .orange)

                    VStack(alignment: .leading, spacing: 2) {
                        if let url = result.url, result.succeeded {
                            Link(result.summary, destination: url)
                                .font(.callout.weight(.medium))
                        } else {
                            Text(result.summary)
                                .font(.callout.weight(.medium))
                        }
                        if let errorMessage = result.errorMessage, !result.succeeded {
                            Text(errorMessage)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    Spacer(minLength: 8)

                    if result.succeeded {
                        if isUndone(result.id) {
                            Text("Undone")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        } else if let undo = result.undo, undo.isAvailable() {
                            Button("Undo") {
                                onUndo(result.id)
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }

            if !payload.allSucceeded, let proposalID = payload.proposalID, let onRetryProposal {
                HStack {
                    Button("Retry remaining", systemImage: "arrow.clockwise") {
                        onRetryProposal(proposalID)
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(payload.allSucceeded ? ZweiTheme.border : Color.orange.opacity(0.45), lineWidth: 1)
        )
    }
}
