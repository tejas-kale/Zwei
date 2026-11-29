import SwiftUI
import ZweiDomain

/// One chat: centred editorial conversation stream and a Claude-inspired floating composer with a model picker.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    @State private var draft = ""

    var body: some View {
        let messages = model.messages(in: chat)
        VStack(spacing: 0) {
            if model.tier(of: chat) == .p2 {
                P2HeaderStrip(macReachability: model.macReachability)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if messages.isEmpty {
                            emptyState
                        } else {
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
                    }
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
                }
                .onChange(of: messages.last?.text) {
                    if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }

            if let approval = model.approvals[chat] {
                ApprovalCard(
                    approval: approval, approve: { model.approve(approval) }, deny: { model.deny(approval) }
                )
                .frame(maxWidth: ZweiTheme.readingMaxWidth)
                .padding(.bottom, 8)
            }

            composer
        }
        .background(ZweiTheme.canvas)
        .navigationTitle(model.chats.first { $0.id == chat }?.title ?? "")
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("What’s on your mind?")
                .font(.system(size: 26, weight: .medium, design: .serif))
                .foregroundStyle(.primary)
            Text("Messages stay private by tier — or pick a model below.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var composerPlaceholder: String {
        model.tier(of: chat) == .p2 ? "Reply privately…" : "Message Zwei…"
    }

    private var composer: some View {
        VStack(spacing: 10) {
            TextField(composerPlaceholder, text: $draft, axis: .vertical)
                .lineLimit(1...8)
                .textFieldStyle(.plain)
                .font(.body)
                .submitLabel(.send)
                .onSubmit(send)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    send()
                    return .handled
                }
                .task(id: trimmedDraft) {
                    // Label the draft once typing pauses.
                    let text = trimmedDraft
                    guard !text.isEmpty else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    await model.labelDraft(text, in: chat)
                }

            HStack(spacing: 8) {
                LabelChip(
                    chat: chat, draft: model.draftLabel(for: trimmedDraft, in: chat), isEmpty: trimmedDraft.isEmpty)

                ModelPickerMenu()

                Spacer()

                if model.isReplying(in: chat) {
                    Button {
                        model.stop(in: chat)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(ZweiTheme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(
                                trimmedDraft.isEmpty ? Color.secondary.opacity(0.35) : ZweiTheme.accent,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedDraft.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(ZweiTheme.borderStrong, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
        .frame(maxWidth: ZweiTheme.readingMaxWidth)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 16)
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

/// Compact model picker menu in the composer bar: Auto (by privacy tier) or any configured model.
struct ModelPickerMenu: View {
    @Environment(AppModel.self) private var model

    private var currentTitle: String {
        guard let selected = model.preferredModel else { return "Auto" }
        return shortName(for: selected)
    }

    var body: some View {
        Menu {
            Button {
                model.preferredModel = nil
            } label: {
                if model.preferredModel == nil {
                    Label("Auto (by privacy tier)", systemImage: "checkmark")
                } else {
                    Text("Auto (by privacy tier)")
                }
            }

            Divider()

            ForEach(model.availablePickerModels, id: \.self) { candidate in
                Button {
                    model.preferredModel = candidate
                } label: {
                    if model.preferredModel == candidate {
                        Label(candidate.displayName, systemImage: "checkmark")
                    } else {
                        Text(candidate.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(currentTitle)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(ZweiTheme.canvas, in: .capsule)
            .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Model: \(currentTitle)")
    }

    private func shortName(for id: ModelID) -> String {
        switch id {
        case .appleOnDevice: "On-Device"
        case .applePrivateCloudCompute: "Apple PCC"
        default:
            if id.provider == ModelID.lmStudioProvider {
                "\(id.model) · Mac"
            } else {
                id.model.split(separator: "/").last.map(String.init) ?? id.model
            }
        }
    }
}

/// The privacy label chip in the composer. Tap to raise P1 to P2 at once; lowering P2 to P1 asks first, and a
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
                if draft == nil, !isEmpty {
                    ProgressView().controlSize(.mini)
                } else if label == .p2 {
                    Image(systemName: "lock.fill").font(.system(size: 9))
                }
                Text(label.name)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(label == .p2 ? ZweiTheme.p2 : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                label == .p2 ? ZweiTheme.p2.opacity(0.14) : Color.secondary.opacity(0.12),
                in: .capsule)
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
            Text("P1 messages can be answered by cloud models.")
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
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.text)
                        .font(.body)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            ZweiTheme.userBubble,
                            in: UnevenRoundedRectangle(
                                topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 4,
                                topTrailingRadius: 16, style: .continuous))
                    if let label = message.label {
                        Text(label.name)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 4)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(message.text.isEmpty && message.status == .streaming ? "…" : message.text)
                    .font(.system(.body, design: .serif))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !message.citations.isEmpty {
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
                    .padding(10)
                    .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(ZweiTheme.border, lineWidth: 1))
                }

                HStack(spacing: 10) {
                    if let author = message.author {
                        Text(author.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    status
                    if canAskStronger {
                        Button("Stronger model", systemImage: "sparkles", action: askStronger)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ZweiTheme.accent)
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch message.status {
        case .stopped, .failed:
            HStack(spacing: 8) {
                Text(statusText).font(.caption).foregroundStyle(.red)
                if isLast {
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                }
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
