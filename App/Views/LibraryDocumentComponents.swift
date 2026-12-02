import SwiftUI
import ZweiDomain
import ZweiMemory

// MARK: - Note Header

/// Header of a Topic note or Core: title, update time, line count, messages it rests on, backlinks, and Core's size
/// meter (Core has no "Forget this note").
struct NoteHeaderView: View {
    let document: NoteDocument
    let onNavigateNote: (String) -> Void
    /// Slot for "Forget this note" on Topic notes (never shown for Core).
    var onForgetNote: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(document.note.title)
                    .font(.system(size: 26, weight: .semibold, design: .serif))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if document.canForget {
                    Button(role: .destructive) {
                        onForgetNote?()
                    } label: {
                        Label("Forget this note", systemImage: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .disabled(onForgetNote == nil)
                    .help("Forget this note")
                }
            }

            // Metadata: update time, lines, messages it rests on.
            HStack(spacing: 12) {
                Label(
                    "Updated \(document.note.updatedAt.formatted(date: .abbreviated, time: .shortened))",
                    systemImage: "clock"
                )
                Text("·")
                Label(lineCountLabel(document.contentLineCount), systemImage: "text.alignleft")
                Text("·")
                Label(
                    "Rests on \(messageCountLabel(document.sources.count))",
                    systemImage: "quote.opening"
                )
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)

            // Core size meter (Core only).
            if let count = document.coreCharacterCount, let limit = document.coreCharacterLimit {
                CoreSizeMeter(characterCount: count, limit: limit, compact: false)
                    .padding(10)
                    .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(ZweiTheme.border, lineWidth: 1)
                    )
            }

            // Backlinks (Links derived view).
            if !document.backlinks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Backlinks")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    FlowBacklinksView(backlinks: document.backlinks, onSelect: onNavigateNote)
                }
            }
        }
    }
}

private struct FlowBacklinksView: View {
    let backlinks: [NoteDocument.Backlink]
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(backlinks) { link in
                    Button {
                        onSelect(link.noteID)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption2)
                            Text(link.title)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(ZweiTheme.accent)
                        .background(ZweiTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Note Document Body

/// Renders a Topic note (or Core) line by line with numbered citations, `✎` hand-edit badges, `[[Note]]` links,
/// line selection, and inline hand-editing.
struct NoteDocumentBodyView: View {
    let document: NoteDocument
    let selectedLineIndex: Int?
    let editingLineIndex: Int?
    let onSelectLine: (Int) -> Void
    let onStartEditing: (Int) -> Void
    let onSaveEdit: (Int, String) async throws -> Void
    let onCancelEdit: () -> Void
    let onNavigateNote: (String) -> Void
    let onSelectCitation: (Int, EntryID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(document.lines) { line in
                if line.isEmpty {
                    Spacer().frame(height: 8)
                } else if editingLineIndex == line.index {
                    LineEditorCard(
                        initialText: line.editableText,
                        isCore: document.note.isCore,
                        otherLinesCharacterCount: otherLinesCharCount(excluding: line.index),
                        onSave: { newText in try await onSaveEdit(line.index, newText) },
                        onCancel: onCancelEdit
                    )
                } else {
                    NoteDocumentLineRow(
                        line: line,
                        isSelected: selectedLineIndex == line.index,
                        onSelect: { onSelectLine(line.index) },
                        onEdit: { onStartEditing(line.index) },
                        onNavigateNote: onNavigateNote,
                        onSelectCitation: { entryID in onSelectCitation(line.index, entryID) }
                    )
                }
            }
        }
    }

    private func otherLinesCharCount(excluding index: Int) -> Int {
        let lines = document.note.body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var total = 0
        for (i, text) in lines.enumerated() where i != index {
            total += text.count
        }
        // Account for newline separators between lines.
        if lines.count > 1 {
            total += lines.count - 1
        }
        return total
    }
}

private struct NoteDocumentLineRow: View {
    let line: NoteDocument.Line
    let isSelected: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onNavigateNote: (String) -> Void
    let onSelectCitation: (EntryID) -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                InlineLineTextView(
                    line: line,
                    onNavigateNote: onNavigateNote,
                    onSelectCitation: onSelectCitation
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            #if os(macOS)
                if isHovering || isSelected {
                    Button {
                        onEdit()
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("Edit line")
                    .accessibilityLabel("Edit line")
                }
            #endif
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? ZweiTheme.accent.opacity(0.10) : (isHovering ? ZweiTheme.surface : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isSelected ? ZweiTheme.accent.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        #if os(macOS)
            .onHover { hovering in isHovering = hovering }
        #endif
    }
}

/// Renders one line's text with clickable `[[Note]]` links (via custom URLs in `AttributedString`) and inline
/// numbered citation pills (`[1]`, `[2]`) or hand-edit badge (`✎`).
struct InlineLineTextView: View {
    let line: NoteDocument.Line
    let onNavigateNote: (String) -> Void
    let onSelectCitation: (EntryID) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(attributedContent)
                .font(lineFont)
                .foregroundStyle(.primary)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "zwei-note",
                        let noteID = url.host(percentEncoded: false)
                    else { return .systemAction }
                    onNavigateNote(noteID)
                    return .handled
                })

            if !line.citations.isEmpty {
                HStack(spacing: 4) {
                    ForEach(line.citations) { citation in
                        Button {
                            onSelectCitation(citation.entryID)
                        } label: {
                            CitationBadgeView(citation: citation)
                        }
                        .buttonStyle(.plain)
                        .help(citation.isHandEdit ? "Your edit" : "Citation [\(citation.number ?? 0)]")
                    }
                }
            }
        }
    }

    private var lineFont: Font {
        if line.isHeading {
            switch line.headingLevel {
            case 1: return .title3.weight(.semibold)
            case 2: return .headline
            default: return .subheadline.weight(.semibold)
            }
        }
        return .body
    }

    private var attributedContent: AttributedString {
        var result = AttributedString()
        let segments = strippedDisplaySegments
        for segment in segments {
            switch segment {
            case .text(let plain):
                result.append(AttributedString(plain))
            case .wikiLink(let target, let resolvedID):
                var linkText = AttributedString(target)
                linkText.foregroundColor = ZweiTheme.accent
                linkText.underlineStyle = .single
                if let resolvedID,
                    let encoded = resolvedID.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
                    let url = URL(string: "zwei-note://\(encoded)")
                {
                    linkText.link = url
                }
                result.append(linkText)
            }
        }
        return result
    }

    /// Strips leading Markdown `# ` prefix for headings while keeping bullets readable (`• `).
    private var strippedDisplaySegments: [NoteDocument.InlineSegment] {
        guard let first = line.segments.first, case .text(let leading) = first else {
            return line.segments
        }
        var updated = line.segments
        if line.isHeading {
            let prefixLen = line.headingLevel + 1
            let trimmed = leading.trimmingCharacters(in: .whitespaces)
            if trimmed.count >= prefixLen {
                updated[0] = .text(String(trimmed.dropFirst(prefixLen)))
            }
        } else if line.isBullet {
            let trimmed = leading.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                updated[0] = .text("• " + String(trimmed.dropFirst(2)))
            }
        }
        return updated
    }
}

/// Numbered citation pill (`1`, `2`) or hand-edit marker (`✎`).
struct CitationBadgeView: View {
    let citation: NoteDocument.CitationRef

    var body: some View {
        Text(citation.isHandEdit ? "✎" : "\(citation.number ?? 0)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(citation.isHandEdit ? ZweiTheme.accent : .secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                (citation.isHandEdit ? ZweiTheme.accent.opacity(0.14) : ZweiTheme.surface),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(
                    citation.isHandEdit ? ZweiTheme.accent.opacity(0.4) : ZweiTheme.borderStrong,
                    lineWidth: 1
                )
            )
            .accessibilityLabel(citation.isHandEdit ? "Your edit" : "Source \(citation.number ?? 0)")
    }
}

// MARK: - Inline Line Editor

/// Inline editor for hand-editing a single line of a Topic note or Core.
struct LineEditorCard: View {
    let initialText: String
    let isCore: Bool
    let otherLinesCharacterCount: Int
    let onSave: (String) async throws -> Void
    let onCancel: () -> Void

    @State private var draft: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        initialText: String,
        isCore: Bool,
        otherLinesCharacterCount: Int,
        onSave: @escaping (String) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialText = initialText
        self.isCore = isCore
        self.otherLinesCharacterCount = otherLinesCharacterCount
        self.onSave = onSave
        self.onCancel = onCancel
        self._draft = State(initialValue: initialText)
    }

    private var estimatedCoreTotal: Int {
        // Account for the ` [UUID]` (39 chars) appended to the edited line.
        otherLinesCharacterCount + draft.trimmingCharacters(in: .whitespacesAndNewlines).count + 39
    }

    private var exceedsCoreLimit: Bool {
        isCore && estimatedCoreTotal > TopicNote.coreCharacterLimit
    }

    private var canSave: Bool {
        !isSaving && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !exceedsCoreLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Edit line…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...6)
                .padding(8)
                .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(ZweiTheme.accent, lineWidth: 1)
                )

            HStack(spacing: 8) {
                Text("Replaces this line’s citations with ✎ Your edit")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if isCore {
                    Text("\(estimatedCoreTotal) / \(TopicNote.coreCharacterLimit)")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(exceedsCoreLimit ? Color.red : Color.secondary)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .disabled(isSaving)
                Button("Save") {
                    Task {
                        isSaving = true
                        errorMessage = nil
                        do {
                            try await onSave(draft)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        isSaving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(ZweiTheme.accent)
                .disabled(!canSave)
            }
        }
        .padding(12)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ZweiTheme.borderStrong, lineWidth: 1)
        )
    }
}

// MARK: - Sources Pane

/// Column 3 on macOS (and the "Sources" sheet on iOS): lists the Source entries a note or line rests on, each with
/// "Show in Chat" and "Forget this message".
struct SourcesPaneView: View {
    let sources: [NoteDocument.SourceReference]
    let totalNoteSourceCount: Int
    let isFilteredToLine: Bool
    let highlightedSourceID: EntryID?
    let onClearLineFilter: () -> Void
    let onShowInChat: (EntryID) -> Void
    var onForgetEntry: ((EntryID) -> Void)? = nil
    /// "Forget line" for the line the pane is filtered to (Mac).
    var onForgetLine: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isFilteredToLine ? "Line sources (\(sources.count))" : "Sources (\(sources.count))")
                    .font(.headline)
                Spacer()
                if isFilteredToLine {
                    if let onForgetLine {
                        Button("Forget line", role: .destructive, action: onForgetLine)
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                    Button("Show all (\(totalNoteSourceCount))", action: onClearLineFilter)
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if sources.isEmpty {
                ContentUnavailableView(
                    isFilteredToLine ? "No citations on this line" : "No sources cited",
                    systemImage: "quote.opening",
                    description: Text(
                        isFilteredToLine
                            ? "Select another line or show all sources for this note."
                            : "Claims written by the Writer or edited by you appear here."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(sources) { source in
                            SourceReferenceCard(
                                source: source,
                                isHighlighted: highlightedSourceID == source.entryID,
                                onShowInChat: { onShowInChat(source.entryID) },
                                onForget: onForgetEntry.map { handler in { handler(source.entryID) } }
                            )
                        }
                    }
                    .padding(14)
                }
            }
        }
    }
}

/// One Source entry card inside the Sources pane or iOS line sheet.
struct SourceReferenceCard: View {
    let source: NoteDocument.SourceReference
    let isHighlighted: Bool
    let onShowInChat: () -> Void
    var onForget: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                CitationBadgeView(
                    citation: NoteDocument.CitationRef(
                        entryID: source.entryID,
                        number: source.number,
                        isHandEdit: source.isHandEdit
                    )
                )
                Text(source.authorLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(source.isHandEdit ? ZweiTheme.accent : .primary)
                Spacer()
                if let writtenAt = source.entry?.writtenAt {
                    Text(writtenAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let text = source.entry?.text, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Source entry \(source.entryID.description.prefix(8))…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button {
                    onShowInChat()
                } label: {
                    Label("Show in Chat", systemImage: "bubble.left.and.bubble.right")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(ZweiTheme.accent)

                Spacer()

                Button(role: .destructive) {
                    onForget?()
                } label: {
                    Label("Forget this message", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(onForget == nil)
                .help("Forget this message")
            }
        }
        .padding(12)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isHighlighted ? ZweiTheme.accent : ZweiTheme.border, lineWidth: isHighlighted ? 1.5 : 1)
        )
    }
}

// MARK: - iOS Note Detail & Line Sheet

#if !os(macOS)
    /// iPhone note screen: header (update time, lines, messages, backlinks, Core size meter), document body with
    /// tappable lines opening the line sheet, and a "Sources" toolbar button listing all sources.
    struct iOSNoteDetailView: View {
        @Environment(AppModel.self) private var model
        let noteID: String
        let highlightedSourceID: EntryID?
        let onNavigateNote: (String) -> Void
        let onShowInChat: (EntryID) -> Void
        let onSaveEdit: (TopicNote, Int, String) async throws -> Void

        @State private var selectedLineForSheet: NoteDocument.Line?
        @State private var showingAllSources = false
        @State private var forgetting: ForgetRequest?

        /// Closes any open sheet, then opens the Forget preview (iOS presents one sheet at a time).
        private func forget(_ target: ForgetTarget) {
            selectedLineForSheet = nil
            showingAllSources = false
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                forgetting = ForgetRequest(target: target)
            }
        }

        var body: some View {
            if let note = model.note(named: noteID) {
                let links = model.noteLinks()
                let document = model.noteDocument(for: note, links: links)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        NoteHeaderView(
                            document: document,
                            onNavigateNote: onNavigateNote
,
                            onForgetNote: document.canForget ? { forget(.note(note.id)) } : nil
                        )

                        Divider()

                        NoteDocumentBodyView(
                            document: document,
                            selectedLineIndex: selectedLineForSheet?.index,
                            editingLineIndex: nil,
                            onSelectLine: { index in
                                selectedLineForSheet = document.lines.first { $0.index == index }
                            },
                            onStartEditing: { index in
                                selectedLineForSheet = document.lines.first { $0.index == index }
                            },
                            onSaveEdit: { index, newText in
                                try await onSaveEdit(note, index, newText)
                            },
                            onCancelEdit: {},
                            onNavigateNote: onNavigateNote,
                            onSelectCitation: { lineIndex, _ in
                                selectedLineForSheet = document.lines.first { $0.index == lineIndex }
                            }
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                }
                .background(ZweiTheme.canvas)
                .navigationTitle(note.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Sources") {
                            showingAllSources = true
                        }
                    }
                }
                .sheet(item: $selectedLineForSheet) { line in
                    iOSLineSheetView(
                        note: note,
                        document: document,
                        line: line,
                        highlightedSourceID: highlightedSourceID,
                        onShowInChat: { entryID in
                            selectedLineForSheet = nil
                            onShowInChat(entryID)
                        },
                        onSaveEdit: { newText in
                            try await onSaveEdit(note, line.index, newText)
                            selectedLineForSheet = nil
                        },
                        onForgetLine: { forget(.line(noteID: note.id, lineIndex: line.index)) },
                        onForgetEntry: { entryID in forget(.entry(entryID)) }
                    )
                    .presentationDetents([.medium, .large])
                }
                .sheet(isPresented: $showingAllSources) {
                    NavigationStack {
                        SourcesPaneView(
                            sources: document.sources,
                            totalNoteSourceCount: document.sources.count,
                            isFilteredToLine: false,
                            highlightedSourceID: highlightedSourceID,
                            onClearLineFilter: {},
                            onShowInChat: { entryID in
                                showingAllSources = false
                                onShowInChat(entryID)
                            },
                            onForgetEntry: { entryID in forget(.entry(entryID)) }
                        )
                        .background(ZweiTheme.canvas)
                        .navigationTitle("Sources")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showingAllSources = false }
                            }
                        }
                    }
                    .presentationDetents([.medium, .large])
                }
                .sheet(item: $forgetting) { request in
                    ForgetPreviewView(request: request)
                }
            } else {
                ContentUnavailableView("Note not found", systemImage: "doc.text")
            }
        }
    }

    /// iPhone line sheet: shows the line, Edit, Forget line, and the line's sources with "Show in Chat".
    private struct iOSLineSheetView: View {
        let note: TopicNote
        let document: NoteDocument
        let line: NoteDocument.Line
        let highlightedSourceID: EntryID?
        let onShowInChat: (EntryID) -> Void
        let onSaveEdit: (String) async throws -> Void
        var onForgetLine: (() -> Void)? = nil
        var onForgetEntry: ((EntryID) -> Void)? = nil

        @State private var isEditing = false

        private var lineSources: [NoteDocument.SourceReference] {
            document.sources(for: line)
        }

        private var otherLinesCharCount: Int {
            let lines = note.body
                .replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
            var total = 0
            for (i, text) in lines.enumerated() where i != line.index {
                total += text.count
            }
            if lines.count > 1 { total += lines.count - 1 }
            return total
        }

        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if isEditing {
                            LineEditorCard(
                                initialText: line.editableText,
                                isCore: note.isCore,
                                otherLinesCharacterCount: otherLinesCharCount,
                                onSave: onSaveEdit,
                                onCancel: { isEditing = false }
                            )
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(line.editableText)
                                    .font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 10) {
                                    Button {
                                        isEditing = true
                                    } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(ZweiTheme.accent)

                                    Button(role: .destructive) {
                                        onForgetLine?()
                                    } label: {
                                        Label("Forget line", systemImage: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(onForgetLine == nil)
                                }
                            }
                            .padding(14)
                            .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(ZweiTheme.border, lineWidth: 1)
                            )
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Sources (\(lineSources.count))")
                                .font(.headline)
                            if lineSources.isEmpty {
                                Text("No sources cited on this line.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(lineSources) { source in
                                    SourceReferenceCard(
                                        source: source,
                                        isHighlighted: highlightedSourceID == source.entryID,
                                        onShowInChat: { onShowInChat(source.entryID) },
                                        onForget: onForgetEntry.map { handler in { handler(source.entryID) } }
                                    )
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .background(ZweiTheme.canvas)
                .navigationTitle("Line")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
#endif
