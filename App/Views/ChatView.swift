import SwiftUI
import ZweiDomain
import ZweiEngine

/// The Chat: one stream of Source with day separators and a floating composer. It opens on the newest page of
/// Source and loads older pages as you scroll to the top.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let openSettings: () -> Void
    @State private var draft = ""
    @State private var forcedBrain: Brain?
    @State private var inspectingTurnCalls: EntryID?
    @FocusState private var isComposerFocused: Bool

    private static let bottom = "chat-bottom"

    var body: some View {
        let timeline = model.timeline
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if model.hasOlder {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .onAppear { model.loadOlder() }
                        }
                        if timeline.entries.isEmpty && model.inFlight == nil {
                            emptyState
                        }
                        ForEach(timeline.days) { day in
                            DaySeparator(day: day.day)
                            ForEach(day.entries) { entry in
                                EntryRow(
                                    entry: entry,
                                    items: timeline.items(for: entry.id),
                                    loadItemContent: { model.itemContent(for: $0) },
                                    canRetry: entry.id == lastRetryableReply(in: timeline) && !model.isReplying,
                                    retry: { model.retry() },
                                    showCalls: { inspectingTurnCalls = $0 }
                                )
                                .id(entry.id)
                            }
                        }
                        if let reply = model.inFlight {
                            InFlightRow(reply: reply)
                        }
                        Color.clear.frame(height: 1).id(Self.bottom)
                    }
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                #if os(iOS)
                    .onTapGesture { isComposerFocused = false }
                #endif
                .onChange(of: timeline.entries.last?.id) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                .onChange(of: model.inFlight?.text) { proxy.scrollTo(Self.bottom, anchor: .bottom) }

                let attentionPosts = needsAttentionPosts(in: timeline)
                if !attentionPosts.isEmpty {
                    NeedsYouTray(posts: attentionPosts) { targetID in
                        withAnimation {
                            proxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
            }

            if !model.canSend && !model.hasGeminiKey {
                missingKey
            }
            composer
        }
        .background(ZweiTheme.canvas)
        .navigationTitle("Zwei")
        .sheet(item: $inspectingTurnCalls) { turnID in
            TurnCallsSheet(turnID: turnID)
        }
    }

    private func needsAttentionPosts(in timeline: ChatTimeline) -> [SourceEntry] {
        timeline.entries.filter { $0.kind == .post && ($0.post?.needsAttention ?? true) }
    }

    /// Retry is offered only on the newest reply, when it was stopped or failed.
    private func lastRetryableReply(in timeline: ChatTimeline) -> EntryID? {
        guard let last = timeline.entries.last(where: { $0.kind == .reply }),
            last.status?.isRetryable == true
        else { return nil }
        return last.id
    }

    private var emptyState: some View {
        Text("What’s on your mind?")
            .font(.system(size: 26, weight: .medium, design: .serif))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
    }

    private var missingKey: some View {
        HStack(spacing: 8) {
            Image(systemName: "key")
            Text("Add your Gemini key in Settings to chat.")
            Button("Open Settings", action: openSettings)
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.top, 8)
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

            forceChip

            if model.isReplying {
                Button {
                    model.stop()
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
                            canSend ? ZweiTheme.accent : Color.secondary.opacity(0.35),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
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

    private var forceChip: some View {
        Menu {
            Button {
                forcedBrain = nil
            } label: {
                if forcedBrain == nil {
                    Label("Auto", systemImage: "checkmark")
                } else {
                    Text("Auto")
                }
            }
            Divider()
            ForEach(Brain.allCases, id: \.self) { brain in
                Button {
                    forcedBrain = brain
                } label: {
                    if forcedBrain == brain {
                        Label(brain.displayName, systemImage: "checkmark")
                    } else {
                        Text(brain.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if let forcedBrain {
                    Circle()
                        .fill(ZweiTheme.brainColor(forcedBrain))
                        .frame(width: 7, height: 7)
                }
                Text("\(forcedBrain?.displayName ?? "Auto") ▾")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(forcedBrain == nil ? .secondary : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                ZweiTheme.canvas,
                in: Capsule())
            .overlay(
                Capsule()
                    .stroke(ZweiTheme.borderStrong, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isReplying)
        .accessibilityLabel(forcedBrain.map { "Force \($0.displayName)" } ?? "Brain routing: Auto")
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !trimmedDraft.isEmpty && model.canSend }

    private func send() {
        let text = trimmedDraft
        guard canSend, !model.isReplying else { return }
        let forced = forcedBrain
        forcedBrain = nil
        model.send(text, force: forced)
        draft = ""
        #if os(iOS)
            isComposerFocused = false
        #endif
    }
}

/// The separator above each day's entries.
private struct DaySeparator: View {
    let day: Date

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(ZweiTheme.border).frame(height: 1)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(ZweiTheme.border).frame(height: 1)
        }
        .padding(.vertical, 4)
    }

    private var label: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }
}

/// One Source entry in the Chat. Kinds the Chat does not render yet are left out.
struct EntryRow: View {
    let entry: SourceEntry
    let items: [SourceEntry]
    let loadItemContent: (ItemVersionID) -> ItemContent?
    let canRetry: Bool
    let retry: () -> Void
    let showCalls: (EntryID) -> Void

    var body: some View {
        switch entry.kind {
        case .message:
            UserBubble(text: entry.text)
        case .toolCall:
            ToolCardView(toolCall: entry, items: items, loadContent: loadItemContent)
        case .item:
            ToolCardView(toolCall: nil, items: [entry], loadContent: loadItemContent)
        case .post:
            PostRow(entry: entry)
        case .reply:
            VStack(alignment: .leading, spacing: 8) {
                if !entry.text.isEmpty {
                    MarkdownText(text: entry.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !entry.citations.isEmpty {
                    Citations(citations: entry.citations)
                }
                HStack(spacing: 10) {
                    if let brain = entry.author?.brain {
                        BrainDot(
                            brain: brain,
                            writtenAt: entry.writtenAt,
                            metadata: entry.turn,
                            turnID: entry.target,
                            showCalls: showCalls
                        )
                    }
                    status
                }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        if let status = entry.status, status.isRetryable {
            HStack(spacing: 8) {
                Text(Self.text(for: status)).font(.caption).foregroundStyle(.red)
                if canRetry {
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private static func text(for status: ReplyStatus) -> String {
        switch status {
        case .stopped: "Stopped"
        case .failed(let failure): failure.message
        case .complete: ""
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

/// Coloured Brain dot under each reply; tapping or clicking opens a pop-up with the Brain, origin, time, tokens,
/// estimated cost and "Show calls".
private struct BrainDot: View {
    let brain: Brain
    let writtenAt: Date
    let metadata: TurnMetadata?
    let turnID: EntryID?
    let showCalls: (EntryID) -> Void
    @State private var showingPopover = false

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            Circle()
                .fill(ZweiTheme.brainColor(brain))
                .frame(width: 8, height: 8)
                .padding(6)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(ZweiTheme.brainColor(brain))
                        .frame(width: 8, height: 8)
                    Text(brain.displayName)
                        .font(.callout.weight(.semibold))
                    if let label = metadata?.origin.label {
                        Text(label)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ZweiTheme.canvas, in: Capsule())
                            .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Text("Time")
                            .foregroundStyle(.secondary)
                        Text(timeText)
                    }
                    GridRow {
                        Text("Tokens")
                            .foregroundStyle(.secondary)
                        Text(tokensText)
                    }
                    GridRow {
                        Text("Est. cost")
                            .foregroundStyle(.secondary)
                        Text(costText)
                            .monospacedDigit()
                    }
                }
                .font(.caption)

                if let turnID {
                    Divider()
                    Button {
                        showingPopover = false
                        showCalls(turnID)
                    } label: {
                        Label("Show calls", systemImage: "list.bullet.rectangle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ZweiTheme.accent)
                }
            }
            .padding(12)
            .frame(minWidth: 210, alignment: .leading)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var accessibilityLabel: String {
        if let label = metadata?.origin.label {
            return "\(brain.displayName), \(label)"
        }
        return brain.displayName
    }

    private var timeText: String {
        let clock = writtenAt.formatted(date: .omitted, time: .shortened)
        guard let ms = metadata?.durationMs else { return clock }
        let duration = ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
        return "\(clock) · \(duration)"
    }

    private var tokensText: String {
        guard let metadata, (metadata.inputTokens != nil || metadata.outputTokens != nil) else { return "—" }
        let input = (metadata.inputTokens ?? 0).formatted()
        let output = (metadata.outputTokens ?? 0).formatted()
        if let cached = metadata.cachedTokens, cached > 0 {
            return "\(input) in · \(output) out (\(cached.formatted()) cached)"
        }
        return "\(input) in · \(output) out"
    }

    private var costText: String {
        if let cost = metadata?.estimatedCostUSD {
            return SpendFormatter.estimatedUSD(cost)
        }
        guard let metadata, (metadata.inputTokens != nil || metadata.outputTokens != nil) else {
            return "—"
        }
        let estimated = GeminiPricing.estimateCostUSD(
            brain: brain,
            inputTokens: metadata.inputTokens ?? 0,
            outputTokens: metadata.outputTokens ?? 0,
            cachedTokens: metadata.cachedTokens ?? 0
        )
        return SpendFormatter.estimatedUSD(estimated)
    }
}

/// A Post in the Chat: Workflow Run Posts and Zwei's notices about itself (belonging to no Workflow).
/// Carries a leading accent rule (red for a failed Run).
private struct PostRow: View {
    let entry: SourceEntry

    private var ruleColor: Color {
        entry.post?.isFailure == true ? .red : ZweiTheme.accent
    }

    private var title: String {
        entry.post?.workflowName ?? "Zwei"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(ruleColor)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ruleColor)
                    Text(entry.writtenAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                MarkdownText(text: entry.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
    }
}

/// Compact "Needs you" tray above the composer listing unacknowledged Posts; tapping jumps to the Post.
private struct NeedsYouTray: View {
    let posts: [SourceEntry]
    let jumpTo: (EntryID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("Needs you")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ZweiTheme.accent)
                ForEach(posts) { post in
                    Button {
                        jumpTo(post.id)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(post.post?.isFailure == true ? Color.red : ZweiTheme.accent)
                                .frame(width: 6, height: 6)
                            Text(label(for: post))
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ZweiTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(ZweiTheme.borderStrong, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: ZweiTheme.readingMaxWidth)
    }

    private func label(for post: SourceEntry) -> String {
        if let name = post.post?.workflowName { return name }
        switch post.post?.noticeKind {
        case .budgetWarning: return "80% of budget"
        case .spendCapReached: return "AI Studio stopped calls"
        case nil: return "Zwei notice"
        }
    }
}

extension EntryID: @retroactive Identifiable {
    public var id: UUID { rawValue }
}

/// The reply of the Turn running now, before it is in Source.
private struct InFlightRow: View {
    let reply: InFlightReply

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if reply.text.isEmpty {
                RespondingIndicator()
            } else {
                MarkdownText(text: reply.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                StreamingPulse()
            }
        }
    }
}

private struct UserBubble: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 48)
            Text(text)
                .font(EntryRow.messageFont)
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
    }
}

private struct Citations: View {
    let citations: [EmailCitation]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sources").font(.caption2.bold()).foregroundStyle(.secondary)
            ForEach(citations, id: \.self) { citation in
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
                        .font(EntryRow.messageFont)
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
    NavigationStack {
        ChatView(openSettings: {})
    }
    .environment(AppModel.preview())
}
