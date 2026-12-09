import SwiftUI
import ZweiDomain
import ZweiEngine
#if os(macOS)
    import AppKit
#endif

/// The Chat: one stream of Source with day separators and a floating composer. It opens on the newest page of
/// Source and loads older pages as you scroll to the top.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let openSettings: () -> Void
    /// Opens Memory directly (the Mac toolbar; on iPhone Memory is a group inside Settings).
    var openMemory: () -> Void = {}
    var openLibrary: (EntryID) -> Void = { _ in }
    private var draft: String { model.composer.draft }
    @State private var forcedBrain: Brain?
    /// Shows the one-line Private note from switching Private on until the next send.
    @State private var showingPrivateNote = false
    @State private var inspectingTurnCalls: EntryID?
    @State private var forgetting: ForgetRequest?
    @State private var showingPalette = false
    @State private var showingWebSearch = false
    @State private var selectedEntryID: EntryID?
    @State private var highlightedEntryID: EntryID?
    @State private var visibleJump: AppModel.JumpRequest?
    @State private var isNearOlderHistory = false
    /// Whether the end of the Chat is on screen ("Jump to latest" shows when it is not).
    @State private var isAtEnd = true
    #if os(iOS)
        @State private var timeRevealOffset: CGFloat = 0
    #endif
    @FocusState private var isComposerFocused: Bool

    private var settingsButton: some View {
        Button(action: openSettings) { Image(systemName: "gearshape") }
            .accessibilityLabel("Settings")
            #if os(macOS)
                // The Settings scene owns ⌘, on the Mac.
                .help("Settings (⌘,)")
            #else
                .help("Settings")
                .keyboardShortcut(",", modifiers: .command)
            #endif
    }

    private static let bottom = "chat-bottom"
    private static let newPostsDivider = "new-posts-divider"
    /// Where the first new Post's divider sits when the Chat opens there: near the top, leaving room above it for the
    /// last message and its reply.
    private static let newPostsAnchor = UnitPoint(x: 0.5, y: 0.25)
    #if os(iOS)
        private static let maxTimeReveal: CGFloat = 54
    #endif

    var body: some View {
        let timeline = model.timeline
        let retryableReply = model.retryableReply(in: timeline)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if model.hasOlder {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .accessibilityLabel("Loading older messages")
                        }
                        if timeline.entries.isEmpty && model.inFlight == nil {
                            emptyState
                        }
                        ForEach(timeline.days) { day in
                            DaySeparator(day: day.day)
                            ForEach(day.entries.filter { isShownAsRow($0, in: timeline) }) { entry in
                                newPostsDivider(above: entry)
                                entryRow(entry, in: timeline, retryableReply: retryableReply)
                            }
                        }
                        // Wait for the jump to become visible before paging past its newly loaded window.
                        if model.hasNewer, visibleJump == model.jumpRequest {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .onScrollVisibilityChange { visible in
                                    if visible { model.loadNewer() }
                                }
                        }
                        if let reply = model.inFlight, !model.hasNewer {
                            InFlightRow(
                                reply: reply,
                                toolCalls: toolCalls(forTurn: reply.message, in: timeline),
                                activeToolName: model.activeToolName,
                                loadItemContent: { model.itemContent(for: $0) })
                        }
                        if !model.hasNewer {
                            ForEach(model.workflowRuns) { run in
                                WorkflowRunRow(run: run)
                            }
                        }
                        Color.clear.frame(height: 1).id(Self.bottom)
                    }
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top < geometry.containerSize.height * 1.5
                } action: { _, nearTop in
                    isNearOlderHistory = nearTop
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - 80
                } action: { _, atEnd in
                    isAtEnd = atEnd
                }
                .task(id: OlderPageKey(
                    isNearTop: isNearOlderHistory, oldest: model.window.first?.id,
                    jumpIsVisible: model.jumpRequest == nil || visibleJump == model.jumpRequest
                )) {
                    if isNearOlderHistory, model.jumpRequest == nil || visibleJump == model.jumpRequest {
                        await model.loadOlder()
                    }
                }
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(model.jumpRequest == nil ? .bottom : .top, for: .initialOffset)
                .scrollDismissesKeyboard(.interactively)
                #if os(iOS)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 14)
                            .onChanged { value in
                                // Only reveal times on predominantly horizontal leftward drags.
                                guard abs(value.translation.width) > abs(value.translation.height),
                                    value.translation.width < 0
                                else { return }
                                timeRevealOffset = min(Self.maxTimeReveal, max(0, -value.translation.width))
                            }
                            .onEnded { _ in
                                guard timeRevealOffset > 0 else { return }
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    timeRevealOffset = 0
                                }
                            }
                    )
                    .onTapGesture { isComposerFocused = false }
                #endif
                // Follow the end only while reading at the end, or after sending: a Post or Run arriving while
                // Tejas reads further up never moves the Chat.
                .onChange(of: timeline.entries.last?.id) {
                    if !model.hasNewer, isAtEnd || timeline.entries.last?.kind == .message {
                        proxy.scrollTo(Self.bottom, anchor: .bottom)
                    }
                }
                .onChange(of: model.workflowRuns) {
                    if !model.hasNewer, isAtEnd {
                        withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                    }
                }
                .onChange(of: model.activeToolName) {
                    if !model.hasNewer, isAtEnd {
                        proxy.scrollTo(Self.bottom, anchor: .bottom)
                    }
                }
                .onChange(of: model.inFlight?.text) {
                    if !model.hasNewer, isAtEnd {
                        proxy.scrollTo(Self.bottom, anchor: .bottom)
                    }
                }
                .task(id: model.jumpRequest?.nonce) {
                    highlightedEntryID = nil
                    // Let the scroll view lay out the replacement window before positioning it.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    guard let request = model.jumpRequest else {
                        proxy.scrollTo(Self.bottom, anchor: .bottom)
                        return
                    }
                    if request.style == .firstNewPost {
                        if model.newPosts?.firstID == request.entryID {
                            proxy.scrollTo(Self.newPostsDivider, anchor: Self.newPostsAnchor)
                        } else {
                            proxy.scrollTo(request.entryID, anchor: Self.newPostsAnchor)
                        }
                        return
                    }
                    proxy.scrollTo(request.entryID, anchor: .center)
                    highlightedEntryID = request.entryID
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        highlightedEntryID = nil
                    }
                }

                // Needs you on the left and "Jump to latest" on the right, in one row so they never overlap.
                let needsYou = needsYouItems(in: timeline)
                let showsJumpToLatest = model.hasNewer || !isAtEnd
                if !needsYou.isEmpty || showsJumpToLatest {
                    HStack(alignment: .bottom, spacing: 8) {
                        if !needsYou.isEmpty {
                            NeedsYouTray(items: needsYou) { targetID in
                                withAnimation {
                                    proxy.scrollTo(targetID, anchor: .center)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        if showsJumpToLatest {
                            Button {
                                if model.hasNewer {
                                    model.jumpToLatest()
                                } else {
                                    withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                                }
                            } label: {
                                Label("Jump to latest", systemImage: "arrow.down")
                                    .font(.caption.weight(.medium))
                                    .fixedSize()
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(ZweiTheme.surface, in: Capsule())
                                    .overlay(Capsule().stroke(ZweiTheme.borderStrong, lineWidth: 1))
                                    .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .frame(maxWidth: ZweiTheme.readingMaxWidth)
                }
            }

            if !model.canSend && !model.hasGeminiKey {
                missingKey
            }
            if showingPrivateNote && model.isPrivateActive {
                Label(AppModel.privateNote, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .padding(.horizontal, 24)
                    .transition(.opacity)
            }
            if model.composer.dictation.explanation != nil {
                dictationExplanation
            }
            if model.isPrivateWarmingUp {
                // You can type and send meanwhile; the send waits for the model.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Warming up the local model…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                .padding(.horizontal, 24)
                .transition(.opacity)
            }
            composer
                // Leaving the Chat (Memory on iPhone, or closing the Mac window) releases the microphone.
                .onDisappear { model.composer.stopDictation() }
        }
        .onChange(of: model.privateSwitchedOnCount) { _, _ in
            forcedBrain = nil
            withAnimation { showingPrivateNote = true }
        }
        .background(ZweiTheme.canvas)
        .navigationTitle("Zwei")
        .toolbar {
            #if os(macOS)
            ToolbarItem(placement: .navigation) { settingsButton }
            #else
            ToolbarItem(placement: .topBarLeading) { settingsButton }
            #endif
            #if os(macOS)
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: openMemory) {
                        Image(systemName: "books.vertical")
                    }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .accessibilityLabel("Memory")
                    .help("Memory (⇧⌘M)")
                    Button {
                        showingPalette = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .keyboardShortcut("k", modifiers: .command)
                    .accessibilityLabel("Search or go to date")
                    .help("Search or go to date (⌘K)")
                }
            #else
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingPalette = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Search or go to date")
                }
            #endif
        }
        .sheet(isPresented: $showingPalette) {
            PaletteView()
        }
        .sheet(isPresented: $showingWebSearch) {
            GeminiSearchView(prompt: draft, brain: forcedBrain ?? .hydrogen)
        }
        .sheet(item: $inspectingTurnCalls) { turnID in
            TurnCallsSheet(turnID: turnID)
        }
        .sheet(item: $forgetting) { request in
            ForgetPreviewView(request: request)
        }
    }

    private var currentTimeRevealOffset: CGFloat {
        #if os(iOS)
            return timeRevealOffset
        #else
            return 0
        #endif
    }

    private func entryRow(_ entry: SourceEntry, in timeline: ChatTimeline, retryableReply: SourceEntry?) -> some View {
        EntryRow(
            entry: entry,
            items: timeline.items(for: entry.id),
            toolGroup: toolGroup(startingAt: entry, in: timeline),
            toolOutputs: toolOutputs(for: entry, in: timeline),
            reactions: timeline.reactionEmojis(for: entry.id),
            alwaysShowActions: entry.id == timeline.newestReplyID
                || timeline.isUnacknowledgedPost(entry),
            isSelected: selectedEntryID == entry.id,
            isHighlighted: highlightedEntryID == entry.id,
            timeRevealOffset: currentTimeRevealOffset,
            loadItemContent: { model.itemContent(for: $0) },
            canRetry: entry.id == retryableReply?.id
                && model.canRetryOnOriginalBrain(entry, usePrivate: usesPrivate),
            canSendWithGemini: entry.id == retryableReply?.id && model.wasPrivate(entry),
            retry: { model.retry(entry, usePrivate: usesPrivate) },
            sendWithGemini: { model.sendWithGemini(entry) },
            openSettings: openSettings,
            showCalls: { inspectingTurnCalls = $0 },
            onTapToggleActions: {
                withAnimation(.easeInOut(duration: 0.15)) {
                    selectedEntryID = selectedEntryID == entry.id ? nil : entry.id
                }
            },
            onReact: { emoji in model.react(emoji, to: entry.id) },
            onShowInLibrary: { openLibrary(entry.id) },
            proposalState: model.proposalState(entry.id, in: timeline),
            isUndone: { writeID in timeline.isUndone(writeID: writeID, in: entry.id) },
            onConfirmProposal: { model.confirmProposal(entry.id) },
            onCancelProposal: { model.cancelProposal(entry.id) },
            onRetryProposal: { proposalID in model.retryProposal(proposalID) },
            onReviseProposal: { isComposerFocused = true },
            onUndoWrite: { writeID in model.undoWrite(writeID: writeID, in: entry.id) },
            onForget: { forgetting = ForgetRequest(target: .entry(entry.id)) },
            workflowDraftConfirmed: entry.kind == .workflowDraft
                && model.isWorkflowDraftConfirmed(entry.id),
            onConfirmWorkflow: { model.confirmWorkflowDraft(entry.id) }
        )
        .id(entry.id)
        .overlay {
            if let request = model.jumpRequest, request.entryID == entry.id {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible { visibleJump = request }
                    }
                    .id(request.nonce)
            }
        }
    }

    /// The "New since your last message" divider when `entry` is the first new Post; it goes once Tejas sends.
    @ViewBuilder private func newPostsDivider(above entry: SourceEntry) -> some View {
        if let newPosts = model.newPosts, newPosts.firstID == entry.id {
            NewPostsDivider(count: newPosts.count)
                .id(Self.newPostsDivider)
        }
    }

    /// Open Proposals and Posts that need you, oldest first.
    private func needsYouItems(in timeline: ChatTimeline) -> [NeedsYouItem] {
        let entries = (model.openProposals(in: timeline) + timeline.needsYouPosts)
            .sorted(by: SourceEntry.ordered(_:before:))
        return entries.map { entry in
            if entry.kind == .proposal {
                let post = entry.target.flatMap { target in timeline.entries.first { $0.id == target } }
                return NeedsYouItem(
                    id: entry.id, title: post?.post?.workflowName ?? NeedsYouItem.proposalTitle(entry),
                    time: entry.writtenAt, isProposal: true, isFailure: false)
            }
            return NeedsYouItem(
                id: entry.id, title: NeedsYouItem.postTitle(entry), time: entry.writtenAt, isProposal: false,
                isFailure: entry.post?.isFailure == true)
        }
    }

    /// Prefetches again if a page leaves the reader near the start of the loaded history.
    private struct OlderPageKey: Hashable {
        let isNearTop: Bool
        let oldest: EntryID?
        let jumpIsVisible: Bool
    }

    /// A Turn's tool calls show as one line: at the first of them once the Turn has ended, and below the message (in
    /// the in-flight row) while it runs. The other tool calls of the Turn are not rows of their own.
    private func isShownAsRow(_ entry: SourceEntry, in timeline: ChatTimeline) -> Bool {
        if entry.kind == .item, let call = entry.target {
            // Items whose tool call is not loaded share one card, shown at the first of them.
            return timeline.entries.first { $0.kind == .item && $0.target == call }?.id == entry.id
        }
        guard entry.kind == .toolCall else { return true }
        if let turn = entry.target, turn == model.inFlight?.message { return false }
        return firstToolCall(of: entry, in: timeline)?.id == entry.id
    }

    private func firstToolCall(of entry: SourceEntry, in timeline: ChatTimeline) -> SourceEntry? {
        guard let turn = entry.target else { return entry }
        return timeline.toolCalls(for: turn).first
    }

    /// Every tool call of `entry`'s Turn with its results, when `entry` is a tool call.
    private func toolGroup(startingAt entry: SourceEntry, in timeline: ChatTimeline) -> [ToolCallResults] {
        if entry.kind == .item, let call = entry.target {
            let items = timeline.entries.filter { $0.kind == .item && $0.target == call }
            return [ToolCallResults(toolCall: nil, items: items)]
        }
        guard entry.kind == .toolCall else { return [] }
        guard let turn = entry.target else {
            return [ToolCallResults(toolCall: entry, items: timeline.items(for: entry.id))]
        }
        return toolCalls(forTurn: turn, in: timeline)
    }

    private func toolOutputs(for entry: SourceEntry, in timeline: ChatTimeline) -> [ToolResultRecord] {
        switch entry.kind {
        case .toolCall:
            guard let turn = entry.target else { return [] }
            return timeline.toolOutputs(for: turn)
        case .reply, .post:
            guard let turn = entry.kind == .post ? entry.id : entry.target else { return entry.toolResults }
            if turn != model.inFlight?.message, !timeline.toolCalls(for: turn).isEmpty { return [] }
            return timeline.toolOutputs(for: turn)
        default:
            return []
        }
    }

    private func toolCalls(forTurn turn: EntryID, in timeline: ChatTimeline) -> [ToolCallResults] {
        timeline.toolCalls(for: turn).map {
            ToolCallResults(toolCall: $0, items: timeline.items(for: $0.id))
        }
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

    #if os(macOS)
        private static let composerRadius: CGFloat = 14
        private static let composerVerticalPadding: CGFloat = 8
        private static let composerControlHeight: CGFloat = 26
        private static let sendButtonDiameter: CGFloat = 26
        private static let composerFont = EntryRow.messageFont
        private static let chipFont: Font = .caption.weight(.medium)
    #else
        private static let composerRadius: CGFloat = 20
        private static let composerVerticalPadding: CGFloat = 4
        private static let composerControlHeight: CGFloat = 44
        private static let sendButtonDiameter: CGFloat = 34
        private static let composerFont: Font = .callout
        private static let chipFont: Font = .callout.weight(.medium)
    #endif

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                TextField("Message Zwei…", text: Bindable(model.composer).draft, axis: .vertical)
                    .focused($isComposerFocused)
                    .lineLimit(1...8)
                    .textFieldStyle(.plain)
                    .font(Self.composerFont)
                    .padding(.vertical, 4)
                    .frame(minHeight: Self.composerControlHeight)
                    #if os(macOS)
                        // Handle both keys here so AppKit's field submission can't send on Shift-Return.
                        .onKeyPress(keys: [.return], phases: .down) { press in
                            guard press.modifiers.intersection([.command, .control, .option]).isEmpty,
                                let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                                !editor.hasMarkedText()
                            else { return .ignored }
                            if press.modifiers.contains(.shift) {
                                editor.insertNewlineIgnoringFieldEditor(nil)
                            } else {
                                send()
                            }
                            return .handled
                        }
                    #else
                        // A hardware keyboard's Return adds the line but also submits, which ends editing; stay in the
                        // field so typing carries on. (The on-screen Return key never submits a vertical field.)
                        .onSubmit {
                            Task { @MainActor in isComposerFocused = true }
                        }
                    #endif
                if !model.composer.volatileText.isEmpty {
                    // Provisional dictation, lighter until it is final and joins the draft.
                    Text(model.composer.volatileText)
                        .font(Self.composerFont)
                        .foregroundStyle(.tertiary)
                        .padding(.bottom, 4)
                        .accessibilityLabel("Hearing: \(model.composer.volatileText)")
                }
            }

            if model.hasGeminiKey && !usesPrivate {
                Button {
                    isComposerFocused = false
                    showingWebSearch = true
                } label: {
                    Image(systemName: "globe")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: Self.composerControlHeight, minHeight: Self.composerControlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isReplying)
                .accessibilityLabel("Search the web with Gemini")
                .help("Search the web with Gemini")
            }

            forceChip

            dictationButton

            if model.isReplying {
                Button {
                    model.stop()
                } label: {
                    composerControl("stop.fill", enabled: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop")
                .help("Stop")
            } else {
                Button(action: send) {
                    composerControl("arrow.up", enabled: canSend)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Send")
                .help("Send (↩)")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, Self.composerVerticalPadding)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: Self.composerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Self.composerRadius, style: .continuous)
                .stroke(isComposerFocused ? ZweiTheme.borderStrong : ZweiTheme.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 8, y: 2)
        .frame(maxWidth: ZweiTheme.readingMaxWidth)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    private func composerControl(_ symbol: String, enabled: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: Self.sendButtonDiameter * 0.46, weight: .bold))
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .frame(width: Self.sendButtonDiameter, height: Self.sendButtonDiameter)
            .background(enabled ? ZweiTheme.accent : Color.secondary.opacity(0.15), in: Circle())
            .frame(width: Self.composerControlHeight, height: Self.composerControlHeight)
            .contentShape(Rectangle())
    }

    /// Tap to listen, tap again to stop. Shows the model download's progress, and a slashed microphone when access was
    /// refused (the line above the composer says how to allow it).
    private var dictationButton: some View {
        let state = model.composer.dictation
        return Button { model.composer.toggleDictation() } label: {
            Group {
                switch state {
                case .downloading(let fraction):
                    ProgressView(value: fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                case .starting:
                    ProgressView().controlSize(.small)
                case .listening:
                    Image(systemName: "mic.fill")
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse, options: .repeating)
                case .denied, .unavailable:
                    Image(systemName: "mic.slash")
                        .foregroundStyle(.secondary)
                case .idle:
                    Image(systemName: "mic")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: Self.composerControlHeight, minHeight: Self.composerControlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.dictationLabel(state))
        .help(Self.dictationLabel(state))
    }

    private static func dictationLabel(_ state: DictationState) -> String {
        switch state {
        case .idle: "Dictate"
        case .downloading(let fraction): "Downloading the dictation model, \(Int(fraction * 100))%. Tap to cancel"
        case .starting: "Starting dictation. Tap to cancel"
        case .listening: "Stop dictating"
        case .denied, .unavailable: state.explanation ?? "Dictation unavailable"
        }
    }

    private var dictationExplanation: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label(model.composer.dictation.explanation ?? "", systemImage: "mic.slash")
            if model.composer.dictation == .denied, let url = Self.microphoneSettingsURL {
                Link("Open Settings", destination: url)
            }
            Spacer(minLength: 0)
            Button("Dismiss", systemImage: "xmark") { model.composer.dismissDictationExplanation() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
        .padding(.horizontal, 24)
        .transition(.opacity)
    }

    private static var microphoneSettingsURL: URL? {
        #if os(macOS)
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        #else
            URL(string: UIApplication.openSettingsURLString)
        #endif
    }

    private var usesPrivate: Bool { model.isPrivateActive && forcedBrain == nil }

    /// Auto and the Gemini Brains can be selected even when Private is the device default.
    private var forceChip: some View {
        Menu {
            Toggle(
                isOn: Binding(
                    get: { usesPrivate },
                    set: { on in
                        if model.isPrivateOn != on { model.setPrivate(on) }
                        forcedBrain = nil
                    })
            ) {
                Label("Private", systemImage: "lock.fill")
            }
            .disabled(!model.isLocalModelAvailable)
            if !model.isLocalModelAvailable {
                Text("Download the local model in Settings")
            }
            Divider()
            Button {
                if model.isPrivateOn { model.setPrivate(false) }
                forcedBrain = nil
            } label: {
                if !usesPrivate && forcedBrain == nil {
                    Label("Auto", systemImage: "checkmark")
                } else {
                    Text("Auto")
                }
            }
            ForEach(Brain.geminiBrains, id: \.self) { brain in
                Button {
                    #if os(macOS)
                        if model.isPrivateOn { model.setPrivate(false) }
                    #endif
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
            HStack(spacing: 4) {
                if usesPrivate {
                    Image(systemName: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ZweiTheme.brainColor(.private))
                } else if let forcedBrain {
                    Circle()
                        .fill(ZweiTheme.brainColor(forcedBrain))
                        .frame(width: 6, height: 6)
                }
                Text(usesPrivate ? Brain.private.displayName : forcedBrain?.displayName ?? "Auto")
                    .font(Self.chipFont)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(forcedBrain == nil && !usesPrivate ? .secondary : .primary)
            .padding(.horizontal, 8)
            .frame(minHeight: Self.composerControlHeight)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isReplying)
        #if os(macOS)
            .help("Choose the Brain for your messages")
        #else
            .help("Choose the Brain for the next message")
        #endif
        .accessibilityLabel(
            usesPrivate
                ? "Private: replies run on this device" : forcedBrain.map { "Force \($0.displayName)" } ?? "Brain routing: Auto")
    }

    /// Provisional dictation counts: Send sends the words as shown.
    private var canSend: Bool {
        let composer = model.composer
        return !(composer.draft + composer.volatileText).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.canSend
    }

    private func send() {
        guard canSend, !model.isReplying else { return }
        showingPrivateNote = false
        model.send(model.composer.takeDraft(), force: forcedBrain, usePrivate: usesPrivate)
        #if os(iOS)
            forcedBrain = nil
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
    /// Every tool call of the Turn with its results, when this row is the Turn's first tool call.
    var toolGroup: [ToolCallResults] = []
    var toolOutputs: [ToolResultRecord] = []
    let reactions: [String]
    let alwaysShowActions: Bool
    let isSelected: Bool
    let isHighlighted: Bool
    let timeRevealOffset: CGFloat
    let loadItemContent: (ItemVersionID) -> ItemContent?
    let canRetry: Bool
    let canSendWithGemini: Bool
    let retry: () -> Void
    /// Retries a failed Private reply as an ordinary routed Turn.
    let sendWithGemini: () -> Void
    /// Opens Settings, where a Private model that won't load can be checked.
    let openSettings: () -> Void
    let showCalls: (EntryID) -> Void
    let onTapToggleActions: () -> Void
    let onReact: (String) -> Void
    let onShowInLibrary: () -> Void
    let proposalState: ProposalState
    let isUndone: (UUID) -> Bool
    let onConfirmProposal: () -> Void
    let onCancelProposal: () -> Void
    let onRetryProposal: (EntryID) -> Void
    let onReviseProposal: () -> Void
    let onUndoWrite: (UUID) -> Void
    var onForget: () -> Void = {}
    var workflowDraftConfirmed: Bool = false
    var onConfirmWorkflow: () -> Void = {}

    @State private var isHovered = false
    @State private var isPopoverOpen = false

    private var showsActionRow: Bool {
        if alwaysShowActions || isPopoverOpen { return true }
        #if os(macOS)
            return isHovered
        #else
            return isSelected
        #endif
    }

    var body: some View {
        switch entry.kind {
        case .message, .reply, .post, .toolCall, .item, .proposal, .writeResult, .workflowDraft:
            rowWithTimestamp {
                entryContent
            }
            .padding(.vertical, isHighlighted ? 4 : 0)
            .padding(.horizontal, isHighlighted ? 6 : 0)
            .background(
                isHighlighted ? ZweiTheme.accent.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            #if os(macOS)
                .onHover { hovering in isHovered = hovering }
            #endif
        case .forgotten:
            ForgottenMarkerRow(entry: entry)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func rowWithTimestamp<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(macOS)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(timeLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                content()
            }
        #else
            ZStack(alignment: .trailing) {
                content()
                    .offset(x: -timeRevealOffset)
                if timeRevealOffset > 1 {
                    Text(timeLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                        .opacity(min(1, Double(timeRevealOffset / 36)))
                }
            }
        #endif
    }

    private var timeLabel: String {
        entry.writtenAt.formatted(date: .omitted, time: .shortened)
    }

    @ViewBuilder
    private var entryContent: some View {
        switch entry.kind {
        case .message:
            VStack(alignment: .trailing, spacing: 6) {
                UserBubble(text: entry.text)
                    #if os(iOS)
                        .onTapGesture(perform: onTapToggleActions)
                    #endif
                ReactionPillsView(emojis: reactions, alignment: .trailing)
                if showsActionRow {
                    ActionRowView(
                        entry: entry,
                        alignment: .trailing,
                        onReact: onReact,
                        onShowInLibrary: onShowInLibrary,
                        onForget: onForget,
                        showCalls: showCalls,
                        isPopoverOpen: $isPopoverOpen
                    )
                }
            }
        case .toolCall:
            ToolCardView(calls: toolGroup, outputs: toolOutputs, loadContent: loadItemContent)
        case .item:
            ToolCardView(
                calls: toolGroup.isEmpty ? [ToolCallResults(toolCall: nil, items: [entry])] : toolGroup,
                loadContent: loadItemContent)
        case .reply:
            VStack(alignment: .leading, spacing: 6) {
                if !toolOutputs.isEmpty {
                    ToolCardView(calls: [], outputs: toolOutputs, loadContent: loadItemContent)
                }
                ReplyBubble {
                    if !entry.text.isEmpty {
                        MarkdownText(text: entry.text)
                    }
                    if !entry.citations.isEmpty {
                        Citations(citations: entry.citations)
                    }
                    status
                }
                #if os(iOS)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTapToggleActions)
                #endif
                ReactionPillsView(emojis: reactions, alignment: .leading)
                if showsActionRow {
                    ActionRowView(
                        entry: entry,
                        alignment: .leading,
                        onReact: onReact,
                        onShowInLibrary: onShowInLibrary,
                        onForget: onForget,
                        showCalls: showCalls,
                        isPopoverOpen: $isPopoverOpen
                    )
                }
            }
        case .post:
            VStack(alignment: .leading, spacing: 6) {
                if !toolOutputs.isEmpty {
                    ToolCardView(calls: [], outputs: toolOutputs, loadContent: loadItemContent)
                }
                PostRow(entry: entry)
                #if os(iOS)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTapToggleActions)
                #endif
                ReactionPillsView(emojis: reactions, alignment: .leading)
                if showsActionRow {
                    ActionRowView(
                        entry: entry,
                        alignment: .leading,
                        onReact: onReact,
                        onShowInLibrary: onShowInLibrary,
                        onForget: onForget,
                        showCalls: showCalls,
                        isPopoverOpen: $isPopoverOpen
                    )
                }
            }
        case .proposal:
            ProposalCardView(
                entry: entry,
                state: proposalState,
                onConfirm: onConfirmProposal,
                onCancel: onCancelProposal,
                onRetry: { onRetryProposal(entry.id) },
                onRevise: onReviseProposal
            )
        case .workflowDraft:
            WorkflowDraftCard(entry: entry, isConfirmed: workflowDraftConfirmed, onConfirm: onConfirmWorkflow)
        case .writeResult:
            WriteResultCardView(
                entry: entry,
                isUndone: isUndone,
                onUndo: onUndoWrite,
                onRetryProposal: onRetryProposal
            )
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        if let status = entry.status, status.isRetryable {
            let opensLocalSettings = if case .failed(let failure) = status {
                failure.pointsToLocalModelSettings
            } else {
                false
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(Self.text(for: status)).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if canRetry || canSendWithGemini || opensLocalSettings {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            failureActions(opensLocalSettings: opensLocalSettings)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) {
                            failureActions(opensLocalSettings: opensLocalSettings)
                        }
                    }
                }
            }
            .font(.callout)
            .controlSize(.regular)
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func failureActions(opensLocalSettings: Bool) -> some View {
        if canRetry {
            Button("Retry", systemImage: "arrow.clockwise", action: retry)
                .buttonStyle(.borderedProminent)
        }
        if canSendWithGemini {
            Button("Send with Gemini", systemImage: "cloud", action: sendWithGemini)
        }
        if opensLocalSettings {
            Button("Settings", systemImage: "gearshape", action: openSettings)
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

/// A divider above the first new Post: what arrived since your last message.
private struct NewPostsDivider: View {
    let count: Int

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(ZweiTheme.accent).frame(height: 1)
            Text("New since your last message · \(count)")
                .font(.caption.weight(.medium))
                .foregroundStyle(ZweiTheme.accent)
                .fixedSize()
            Rectangle().fill(ZweiTheme.accent).frame(height: 1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// One row of the Needs you list: an open Proposal or a Post that needs you.
private struct NeedsYouItem: Identifiable, Equatable {
    let id: EntryID
    let title: String
    let time: Date
    let isProposal: Bool
    let isFailure: Bool

    static func postTitle(_ post: SourceEntry) -> String {
        if let name = post.post?.workflowName { return name }
        switch post.post?.noticeKind {
        case .budgetWarning: return "80% of budget"
        case .spendCapReached: return "AI Studio stopped calls"
        case nil: return "Zwei notice"
        }
    }

    /// For a Proposal with no Post to name its Workflow (one made in a Chat Turn).
    static func proposalTitle(_ proposal: SourceEntry) -> String {
        let count = proposal.proposal?.writes.count ?? 0
        if count == 1, let first = proposal.proposal?.writes.first {
            return first.summary
        }
        return "\(count) writes"
    }
}

/// "N need you" pill above the composer for open Proposals and unacknowledged Posts. With one item it jumps straight
/// to it; with more it opens a list above itself, oldest first, where a row jumps to its entry and closes the list.
private struct NeedsYouTray: View {
    let items: [NeedsYouItem]
    let jumpTo: (EntryID) -> Void
    @State private var expanded = false

    var body: some View {
        pill
            // The list floats above the pill rather than widening the row, so "Jump to latest" keeps its place.
            .overlay(alignment: .topLeading) {
                if expanded && items.count > 1 {
                    list
                        .alignmentGuide(.top) { $0[.bottom] + 6 }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .onChange(of: items.count) { _, count in
                if count <= 1 { expanded = false }
            }
    }

    private var pill: some View {
        Button {
            if items.count == 1, let only = items.first {
                jumpTo(only.id)
            } else {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(ZweiTheme.accent)
                    .frame(width: 7, height: 7)
                Text("\(items.count) need you")
                    .font(.caption.weight(.semibold))
                if items.count > 1 {
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.caption2)
                }
            }
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ZweiTheme.surface, in: Capsule())
            .overlay(Capsule().stroke(ZweiTheme.borderStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { expanded = false }
                        jumpTo(item.id)
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(item.isFailure ? Color.red : ZweiTheme.accent)
                                .frame(width: 6, height: 6)
                            Text(item.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            if item.isProposal {
                                Text("Proposal")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(ZweiTheme.accent)
                            }
                            Spacer(minLength: 12)
                            Text(timeLabel(item.time))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if item.id != items.last?.id {
                        Divider().padding(.leading, 26)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 280)
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ZweiTheme.borderStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
    }

    private func timeLabel(_ time: Date) -> String {
        Calendar.current.isDateInToday(time)
            ? time.formatted(date: .omitted, time: .shortened)
            : time.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}

extension EntryID: @retroactive Identifiable {
    public var id: UUID { rawValue }
}

/// The reply of the Turn running now, before it is in Source.
/// While it runs, the Turn's tool calls show above it as one ticker naming the tool called last.
private struct InFlightRow: View {
    let reply: InFlightReply
    let toolCalls: [ToolCallResults]
    let activeToolName: String?
    let loadItemContent: (ItemVersionID) -> ItemContent?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if activeToolName != nil || !toolCalls.isEmpty {
                ToolCardView(
                    calls: toolCalls, liveToolName: reply.text.isEmpty ? activeToolName : nil,
                    loadContent: loadItemContent)
            }
            if reply.text.isEmpty {
                RespondingIndicator()
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ReplyBubble { MarkdownText(text: reply.text) }
                    StreamingPulse()
                }
            }
        }
    }
}

/// A Workflow Run on this device: "Morning brief: running…" with a spinner, styled like the Post it will become; once
/// it ends without a Post it says so briefly.
private struct WorkflowRunRow: View {
    let run: WorkflowRunStatus

    private var ruleColor: Color {
        run.phase == .failed ? .red : ZweiTheme.accent
    }

    private var status: String {
        switch run.phase {
        case .running: "Running…"
        case .quiet: "Nothing worth posting this time."
        case .failed: "This attempt failed. Zwei will retry, and posts here if it gives up."
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(ruleColor.opacity(run.phase == .running ? 0.5 : 1))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 6) {
                Text(run.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ruleColor)
                HStack(spacing: 8) {
                    if run.phase == .running {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .transition(.opacity)
    }
}

/// Zwei's side of the Chat: a bubble that hugs its text, mirroring `UserBubble` on the leading edge.
private struct ReplyBubble<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) { content }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    ZweiTheme.surface,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 16, bottomLeadingRadius: 4, bottomTrailingRadius: 16,
                        topTrailingRadius: 16, style: .continuous)
                )
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 16, bottomLeadingRadius: 4, bottomTrailingRadius: 16,
                        topTrailingRadius: 16, style: .continuous
                    )
                    .stroke(ZweiTheme.border, lineWidth: 1)
                )
            Spacer(minLength: 48)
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
        .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ZweiTheme.border, lineWidth: 1))
    }
}

/// Renders assistant Markdown: fenced code blocks, blockquotes, headings, clean bullets, and inline
/// emphasis/code/links.
struct MarkdownText: View {
    let text: String
    var font: Font = EntryRow.messageFont
    var lineSpacing: CGFloat = 6
    var inlineContent: (String) -> AttributedString = MarkdownFormatting.inlineContent

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MarkdownFormatting.parseBlocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let content):
                    Text(inlineContent(content))
                        .font(font)
                        .lineSpacing(lineSpacing)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                case .heading(let level, let content):
                    Text(inlineContent(content))
                        .font(headingFont(for: level))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                case .quote(let content):
                    MarkdownText(text: content, font: font, lineSpacing: lineSpacing, inlineContent: inlineContent)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                        .padding(.vertical, 2)
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(ZweiTheme.borderStrong)
                                .frame(width: 3)
                        }
                case .thematicBreak:
                    Divider()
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
                    .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(ZweiTheme.border, lineWidth: 1))
                }
            }
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .system(size: 19, weight: .semibold)
        case 2: .system(size: 17, weight: .semibold)
        default: .system(size: 15.5, weight: .semibold)
        }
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
