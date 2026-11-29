import SwiftUI
import ZweiDomain

/// One chat: its messages and the composer. Renders the model's state and sends intents; nothing more.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    @State private var draft = ""

    var body: some View {
        let messages = model.messages(in: chat)
        VStack(spacing: 0) {
            if model.tier(of: chat) == .p2 { P2Banner(macReachability: model.macReachability) }
            ForEach(model.missingSetup, id: \.self) { gap in
                Text("\(gap.title): \(gap.fallback)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                    .background(.bar)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(messages) { message in
                            let isLast = message.id == messages.last?.id
                            MessageRow(
                                message: message, isLast: isLast,
                                canAskStronger: isLast && model.canAskStronger(in: chat),
                                retry: { model.retry(in: chat) },
                                askStronger: { model.askStronger(in: chat) }
                            )
                            .id(message.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: messages.last?.text) {
                    if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            if let approval = model.approvals[chat] {
                ApprovalCard(
                    approval: approval, approve: { model.approve(approval) }, deny: { model.deny(approval) })
            }
            Divider()
            composer
        }
        .navigationTitle(model.chats.first { $0.id == chat }?.title ?? "")
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            LabelChip(chat: chat, draft: model.draftLabel(for: trimmedDraft, in: chat), isEmpty: trimmedDraft.isEmpty)

            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .onSubmit(send)
                .task(id: trimmedDraft) {
                    // Label the draft once typing pauses.
                    let text = trimmedDraft
                    guard !text.isEmpty else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    await model.labelDraft(text, in: chat)
                }

            if model.isReplying(in: chat) {
                Button("Stop", systemImage: "stop.circle.fill") { model.stop(in: chat) }
                    .labelStyle(.iconOnly)
                    .font(.title2)
            } else {
                Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding()
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        let text = trimmedDraft
        guard !text.isEmpty, !model.isReplying(in: chat) else { return }
        // Not yet labelled: send as P2 (fail closed).
        model.send(text, label: model.draftLabel(for: text, in: chat)?.label ?? .p2, in: chat)
        draft = ""
    }
}

/// The privacy label chip by the send button. Tap to raise P1 to P2 at once; lowering P2 to P1 asks first, and a
/// rule-forced P2 explains why it cannot be lowered.
struct LabelChip: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    /// The engine's label for the current text; `nil` until it has been classified.
    let draft: DraftLabel?
    let isEmpty: Bool
    @State private var confirmingLower = false
    @State private var explainingRules = false

    private var label: Tier { draft?.label ?? .p2 }

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 4) {
                if draft == nil, !isEmpty { ProgressView().controlSize(.mini) }
                Text(label.name)
            }
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(label == .p2 ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.15), in: .capsule)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(draft == nil)
        .accessibilityLabel("Privacy label \(label.name)")
        .accessibilityHint(label == .p1 ? "Raises the label to P2" : "Asks before lowering the label to P1")
        .confirmationDialog("Lower to P1?", isPresented: $confirmingLower) {
            Button("Lower to P1", role: .destructive) { model.relabel(to: .p1, confirmed: true, in: chat) }
            Button("Keep P2", role: .cancel) {}
        } message: {
            Text("Are you sure? P1 messages can be answered by cloud models.")
        }
        .alert("This message stays P2", isPresented: $explainingRules) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("It contains \(ruleDescription), so Zwei treats it as sensitive.")
        }
    }

    private func tap() {
        guard let draft else { return }
        if draft.label == .p1 {
            model.relabel(to: .p2, in: chat)
        } else if draft.isForcedByRules {
            explainingRules = true
        } else {
            confirmingLower = true
        }
    }

    private var ruleDescription: String {
        guard case .rules(let rules) = draft?.reason else { return "sensitive details" }
        return rules.map { rule in
            switch rule {
            case .emailAddress: "an email address"
            case .iban: "an IBAN"
            case .phoneNumber: "a phone number"
            case .keyLikeString: "something like a key or password"
            }
        }.formatted(.list(type: .and))
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    let canAskStronger: Bool
    let retry: () -> Void
    let askStronger: () -> Void

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
                if message.role == .assistant, let author = message.author {
                    Text(author.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(message.text.isEmpty && message.status == .streaming ? "…" : message.text)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(
                        message.role == .user ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12),
                        in: .rect(cornerRadius: 12))
                if message.role == .user, let label = message.label {
                    Text(label.name).font(.caption2).foregroundStyle(.secondary)
                }
                if message.role == .assistant, !message.citations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Sources").font(.caption2.bold()).foregroundStyle(.secondary)
                        ForEach(message.citations, id: \.self) { citation in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(citation.subject.isEmpty ? "(No subject)" : citation.subject)
                                    .font(.caption.weight(.medium))
                                Text("\(citation.sender) · \(citation.date)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 8))
                }
                status
                if canAskStronger {
                    Button("Ask a stronger model", systemImage: "sparkles", action: askStronger).font(.caption)
                }
            }
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }

    @ViewBuilder private var status: some View {
        switch message.status {
        case .stopped, .failed:
            HStack(spacing: 8) {
                Text(statusText).font(.caption).foregroundStyle(.red)
                if isLast { Button("Retry", systemImage: "arrow.clockwise", action: retry).font(.caption) }
            }
        case .streaming, .complete:
            EmptyView()
        }
    }

    private var statusText: String {
        switch message.status {
        case .stopped: "Stopped"
        case .failed(let failure): failure.message
        case .streaming, .complete: ""
        }
    }
}

#Preview {
    let model = AppModel.preview()
    NavigationStack {
        if let chat = model.chats.first { ChatView(chat: chat.id) }
    }
    .environment(model)
}
