import SwiftUI
import ZweiDomain
import ZweiEngine

/// Single compact "Setup" indicator replacing verbose setup-gap banners.
struct SetupIndicator: View {
    let gapCount: Int

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(gapCount == 0 ? Color.green : ZweiTheme.p2)
                .frame(width: 7, height: 7)
            Text("Setup")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if gapCount > 0 {
                Text("\(gapCount)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ZweiTheme.p2)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(ZweiTheme.p2.opacity(0.15), in: .capsule)
            }
        }
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(ZweiTheme.border, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(gapCount == 0 ? "Setup complete" : "Setup: \(gapCount) items remaining")
    }
}

/// Shows whether the Mac's LM Studio model is reachable right now.
struct MacReachabilityBadge: View {
    let status: MacReachability

    var body: some View {
        HStack(spacing: 5) {
            if status == .checking {
                ProgressView().controlSize(.mini)
            } else {
                Circle()
                    .fill(dotColour)
                    .frame(width: 7, height: 7)
            }
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }

    private var dotColour: Color {
        switch status {
        case .reachable: ZweiTheme.green
        case .unreachable: ZweiTheme.p2
        case .checking, .notConfigured: .secondary
        }
    }

    private var label: String {
        switch status {
        case .reachable: "Mac ready"
        case .unreachable: "Mac offline"
        case .checking: "Checking…"
        case .notConfigured: "Mac unset"
        }
    }
}

/// Compact single-line P2 header strip (replaces the verbose P2Banner paragraph).
struct P2HeaderStrip: View {
    var macReachability: MacReachability = .notConfigured

    var body: some View {
        HStack(spacing: 8) {
            Label("Private · P2", systemImage: "lock.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ZweiTheme.p2)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(ZweiTheme.p2.opacity(0.13), in: .capsule)
            Spacer()
            MacReachabilityBadge(status: macReachability)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    macReachability == .reachable ? ZweiTheme.green.opacity(0.12) : Color.secondary.opacity(0.08),
                    in: .capsule)
        }
        .frame(maxWidth: ZweiTheme.readingMaxWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}

/// The approval card: a P2 call would go to OpenRouter. It shows the model, the provider and exactly what would be
/// sent; approving lets that one call through.
struct ApprovalCard: View {
    let approval: ApprovalRequest
    let approve: () -> Void
    let deny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Send this sensitive chat to OpenRouter?", systemImage: "exclamationmark.shield")
                .font(.headline)
            LabeledContent("Model", value: approval.model.model)
            LabeledContent("Provider", value: "\(approval.provider), zero data retention")
            Text("Exactly what would be sent:").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(approval.transcript.enumerated()), id: \.offset) { _, turn in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(roleLabel(for: turn.role)).font(.caption2.bold())
                            Text(turn.text).font(.caption).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200)
            .padding(8)
            .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 8))
            Text("Covers this one call only.").font(.caption2).foregroundStyle(.secondary)
            HStack {
                Button("Deny", role: .cancel, action: deny)
                Spacer()
                Button("Send to OpenRouter", action: approve)
                    .buttonStyle(.borderedProminent)
                    .tint(ZweiTheme.accent)
            }
        }
        .padding()
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ZweiTheme.p2.opacity(0.6), lineWidth: 1))
        .padding(.horizontal)
    }

    private func roleLabel(for role: ApprovalRequest.Turn.Role) -> String {
        switch role {
        case .user: "You"
        case .assistant: "Assistant"
        case .tool(let name): "Tool (\(name))"
        }
    }
}
