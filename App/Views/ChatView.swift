import SwiftUI
import ZweiDomain

/// The Chat: centred editorial conversation stream and a floating composer. A stub until the single Chat lands on
/// Source.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatID
    @State private var draft = ""
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let messages = model.messages(in: chat)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if messages.isEmpty {
                            emptyState
                        } else {
                            ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                                MessageRow(
                                    message: message,
                                    isLast: index == messages.count - 1,
                                    retry: { model.retry(in: chat) }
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

            composer
        }
        .background(ZweiTheme.canvas)
        .navigationTitle("Zwei")
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("What’s on your mind?")
                .font(.system(size: 26, weight: .medium, design: .serif))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message Zwei…", text: $draft, axis: .vertical)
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
        model.send(text, in: chat)
        draft = ""
        #if os(iOS)
            isComposerFocused = false
        #endif
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    let retry: () -> Void

    var body: some View {
        if message.role == .user {
            HStack(alignment: .center, spacing: 8) {
                Spacer(minLength: 48)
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
        if let chat = model.chat { ChatView(chat: chat) }
    }
    .environment(model)
}
