import SwiftUI
import ZweiDomain

/// One chat: centred editorial conversation stream and a Claude-inspired floating composer with a model picker.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    var onSelectChat: (ChatID) -> Void = { _ in }
    @State private var draft = ""
    @FocusState private var isComposerFocused: Bool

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
                            let chatTier = model.tier(of: chat)
                            ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                                let isLast = index == messages.count - 1
                                let pairedReply: ChatMessage? =
                                    if message.role == .user, index + 1 < messages.count,
                                        messages[index + 1].role == .assistant
                                    {
                                        messages[index + 1]
                                    } else {
                                        nil
                                    }
                                MessageRow(
                                    message: message,
                                    pairedReply: pairedReply,
                                    chatTier: chatTier,
                                    isLast: isLast,
                                    canAskStronger: isLast && model.canAskStronger(in: chat),
                                    canForkToMac: isLast && model.canForkToMac(in: chat),
                                    retry: { model.retry(in: chat) },
                                    askStronger: { model.askStronger(in: chat) },
                                    forkToMac: {
                                        Task {
                                            if let forked = await model.forkToMac(in: chat) {
                                                onSelectChat(forked)
                                            }
                                        }
                                    }
                                )
                                .id(message.id)
                            }
                            if model.isPreparingReply(in: chat) {
                                RespondingIndicator()
                                    .id("preparing-reply")
                            }
                        }
                    }
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
                }
                .scrollDismissesKeyboard(.interactively)
                #if os(iOS)
                    .onTapGesture { isComposerFocused = false }
                #endif
                .onChange(of: messages.count) {
                    if model.isPreparingReply(in: chat) {
                        proxy.scrollTo("preparing-reply", anchor: .bottom)
                    } else if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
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
                .focused($isComposerFocused)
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

                Spacer()

                ModelPickerMenu()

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
        #if os(iOS)
            isComposerFocused = false
        #endif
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
            HStack(spacing: 5) {
                Text(currentTitle)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ZweiTheme.canvas.opacity(0.8), in: .capsule)
            .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Model: \(currentTitle)")
    }

    private func shortName(for id: ModelID) -> String {
        switch id {
        case .appleOnDevice: "On-Device"
        case .applePrivateCloudCompute: "Apple PCC"
        case .gemma4E2B: "Gemma 4 E2B"
        case .gemma4E4B: "Gemma 4 E4B"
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
                Text("\(label.displayName) · \(label.name)")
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
    let pairedReply: ChatMessage?
    let chatTier: Tier
    let isLast: Bool
    let canAskStronger: Bool
    let canForkToMac: Bool
    let retry: () -> Void
    let askStronger: () -> Void
    let forkToMac: () -> Void

    @State private var isHoveringUserPrompt = false
    @State private var showingPromptInfo = false

    var body: some View {
        if message.role == .user {
            HStack(alignment: .center, spacing: 8) {
                Spacer(minLength: 48)

                Button {
                    showingPromptInfo.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                #if os(macOS)
                    .opacity(isHoveringUserPrompt || showingPromptInfo ? 0.75 : 0)
                    .animation(.easeInOut(duration: 0.15), value: isHoveringUserPrompt || showingPromptInfo)
                #else
                    .opacity(showingPromptInfo ? 0.85 : 0.35)
                #endif
                .accessibilityLabel("Prompt details")
                .popover(isPresented: $showingPromptInfo, arrowEdge: .leading) {
                    PromptDetailsPopover(message: message, reply: pairedReply, chatTier: chatTier)
                }

                Text(message.text)
                    .font(Self.messageFont)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        ZweiTheme.userBubble,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 4,
                            topTrailingRadius: 16, style: .continuous))
            }
            #if os(macOS)
                .onHover { isHoveringUserPrompt = $0 }
            #endif
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if message.text.isEmpty && message.status == .streaming {
                    RespondingIndicator()
                } else {
                    MarkdownText(text: message.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if message.status == .streaming {
                        StreamingPulse()
                    }
                }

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

                if canForkToMac {
                    Button(action: forkToMac) {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Ask Mac model")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ZweiTheme.surface, in: .capsule)
                        .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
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

    static var messageFont: Font {
        #if os(macOS)
            .system(size: 14.5, weight: .regular)
        #else
            .body
        #endif
    }
}

/// Popover showing routing, privacy tier, model, and execution location for one user prompt.
private struct PromptDetailsPopover: View {
    let message: ChatMessage
    let reply: ChatMessage?
    let chatTier: Tier

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Request details")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Divider()

            detailRow("Prompt tier", value: message.label?.name ?? "Unlabelled")
            detailRow("Chat tier", value: chatTier.name)
            detailRow("Model", value: reply?.author?.model ?? "Pending…")
            detailRow("Processed on", value: locationDescription(for: reply?.author))
            detailRow("Status", value: statusDescription(for: reply?.status))
            detailRow("Sent", value: message.createdAt.formatted(date: .abbreviated, time: .shortened))
        }
        .padding(14)
        .frame(minWidth: 260)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .multilineTextAlignment(.trailing)
        }
    }

    private func locationDescription(for author: ModelID?) -> String {
        guard let author else { return "Pending…" }
        switch author {
        case .appleOnDevice:
            return "On-device (Apple)"
        case .applePrivateCloudCompute:
            return "Apple Private Cloud Compute"
        case .gemma4E2B, .gemma4E4B:
            return "On-device (MLX · Gemma 4)"
        default:
            if author.provider == ModelID.lmStudioProvider {
                return "Your Mac (LM Studio)"
            } else if author.provider == ModelID.openRouterProvider {
                return "OpenRouter (Zero retention)"
            } else {
                return author.provider
            }
        }
    }

    private func statusDescription(for status: MessageStatus?) -> String {
        switch status {
        case .complete: "Complete"
        case .streaming: "Streaming"
        case .stopped: "Stopped"
        case .failed(let failure): "Failed (\(failure.message))"
        case nil: "Pending"
        }
    }
}

/// Renders assistant Markdown: fenced code blocks, headings, clean bullets, and inline emphasis/code/links.
private struct MarkdownText: View {
    let text: String

    private enum Block: Hashable {
        case text(String)
        case heading(level: Int, text: String)
        case code(language: String?, content: String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let content):
                    inlineText(content)
                        .font(MessageRow.messageFont)
                        .lineSpacing(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .heading(let level, let content):
                    inlineText(content)
                        .font(headingFont(for: level))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                case .code(let language, let content):
                    VStack(alignment: .leading, spacing: 0) {
                        if let language, !language.isEmpty {
                            Text(language)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(content)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(12)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(ZweiTheme.border, lineWidth: 1))
                }
            }
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let parsed = try? AttributedString(markdown: raw, options: options) {
            return Text(parsed)
        }
        return Text(raw)
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .system(size: 19, weight: .semibold)
        case 2: .system(size: 17, weight: .semibold)
        default: .system(size: 15.5, weight: .semibold)
        }
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var textLines: [String] = []
        var inCode = false
        var codeLanguage: String?
        var codeLines: [String] = []

        func flushText() {
            while textLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { textLines.removeFirst() }
            while textLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { textLines.removeLast() }
            guard !textLines.isEmpty else { return }
            result.append(.text(textLines.joined(separator: "\n")))
            textLines.removeAll()
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(language: codeLanguage, content: codeLines.joined(separator: "\n")))
                    inCode = false
                    codeLanguage = nil
                    codeLines.removeAll()
                } else {
                    flushText()
                    inCode = true
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                }
                continue
            }

            if inCode {
                codeLines.append(line)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushText()
                result.append(.heading(level: heading.level, text: heading.text))
            } else {
                textLines.append(Self.normalizeBullet(line))
            }
        }

        if inCode {
            result.append(.code(language: codeLanguage, content: codeLines.joined(separator: "\n")))
        } else {
            flushText()
        }

        return result.isEmpty ? [.text(text)] : result
    }

    private static func normalizeBullet(_ line: String) -> String {
        let leadingSpaces = line.prefix { $0 == " " }
        let rest = line.dropFirst(leadingSpaces.count)
        if rest.hasPrefix("* ") || rest.hasPrefix("- ") {
            return "\(leadingSpaces)• \(rest.dropFirst(2))"
        }
        return line
    }

    private func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...4).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        return (hashes.count, String(rest.dropFirst()))
    }
}

/// Smooth wave of three pulsing dots shown while waiting for the first token.
private struct RespondingIndicator: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = sin(time * 4.2 - Double(index) * 0.75)
                    let scale = 0.72 + 0.36 * (phase + 1) / 2
                    let opacity = 0.3 + 0.7 * (phase + 1) / 2
                    Circle()
                        .fill(ZweiTheme.accent)
                        .frame(width: 7, height: 7)
                        .scaleEffect(scale)
                        .opacity(opacity)
                        .offset(y: -2.5 * (phase + 1) / 2)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 2)
        }
        .accessibilityLabel("Responding")
    }
}

/// Subtle breathing dot shown below streaming assistant text while tokens are arriving.
private struct StreamingPulse: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let pulse = (sin(time * 4.5) + 1) / 2
            HStack(spacing: 6) {
                Circle()
                    .fill(ZweiTheme.accent)
                    .frame(width: 6, height: 6)
                    .scaleEffect(0.75 + 0.35 * pulse)
                    .opacity(0.35 + 0.65 * pulse)
                Text("Responding…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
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
