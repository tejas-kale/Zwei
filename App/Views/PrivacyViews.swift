import SwiftUI
import ZweiDomain
import ZweiEngine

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
                    .frame(width: 8, height: 8)
            }
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }

    private var dotColour: Color {
        switch status {
        case .reachable: .green
        case .unreachable: .orange
        case .checking, .notConfigured: .secondary
        }
    }

    private var label: String {
        switch status {
        case .reachable: "Mac reachable"
        case .unreachable: "Mac offline"
        case .checking: "Checking Mac…"
        case .notConfigured: "No Mac model"
        }
    }
}

/// The banner on a P2 chat: it says why the chat is answered by on-device or private models, and that it stays so.
struct P2Banner: View {
    var macReachability: MacReachability = .notConfigured

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Label {
                Text(
                    "Sensitive chat (P2): answered on-device, by your Mac when reachable, or by Private Cloud Compute. "
                        + "It stays P2; start a new chat for stronger models."
                )
            } icon: {
                Image(systemName: "lock.shield")
            }
            Spacer(minLength: 8)
            MacReachabilityBadge(status: macReachability)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.2))
        .accessibilityElement(children: .combine)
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
            .background(Color.secondary.opacity(0.1), in: .rect(cornerRadius: 8))
            Text("Approving covers this one call only.").font(.caption2).foregroundStyle(.secondary)
            HStack {
                Button("Deny", role: .cancel, action: deny)
                Spacer()
                Button("Send to OpenRouter", action: approve).buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(.background, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange, lineWidth: 1))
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
