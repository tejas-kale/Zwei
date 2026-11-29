import SwiftUI
import ZweiDomain

/// One chat: its messages and the composer. Renders the model's state and sends intents; nothing more.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    @State private var draft = ""
    @State private var label: Tier = .p1

    var body: some View {
        let messages = model.messages(in: chat)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(messages) { message in
                            MessageRow(message: message, isLast: message.id == messages.last?.id) {
                                model.retry(in: chat)
                            }
                            .id(message.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: messages.last?.text) {
                    if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            composer
        }
        .navigationTitle(model.chats.first { $0.id == chat }?.title ?? "")
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Picker("Privacy label", selection: $label) {
                    Text("P1 · personal").tag(Tier.p1)
                    Text("P2 · sensitive").tag(Tier.p2)
                }
            } label: {
                Text(label.name)
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(label == .p2 ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.15), in: .capsule)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Privacy label \(label.name)")

            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .onSubmit(send)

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

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !model.isReplying(in: chat) else { return }
        model.send(text, label: label, in: chat)
        draft = ""
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    let retry: () -> Void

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
                status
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
        case .failed(.timedOut): "The model took too long to answer"
        case .failed(.interrupted): "Interrupted when Zwei closed"
        case .failed(.providerError(let detail)): "Failed: \(detail)"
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
