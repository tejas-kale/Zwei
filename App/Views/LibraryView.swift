import SwiftUI
import ZweiDomain
import ZweiMemory

/// The Library: Zwei's long-term memory (Core and Topic notes).
///
/// - On macOS: three columns — sidebar (search, Core pinned, Topic notes with line counts and last update, Writer
///   status at the foot), the note as a document with numbered citations and `[[Note]]` links, and a sources pane
///   with "Show in Chat".
/// - On iPhone: list (Core card, then notes, Writer status at the foot) → note → line sheet.
///
/// Only Links appear as derived views (`[[Note]]` links and header backlinks); Recent and Timeline stay model-facing.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    var openChat: (EntryID) -> Void = { _ in }
    var backTitle = "Settings"
    var onBack: (() -> Void)?

    @State private var searchQuery = ""
    @State private var selectedNoteID: String?
    @State private var selectedLineIndex: Int?
    @State private var editingLineIndex: Int?
    @State private var highlightedSourceID: EntryID?
    @State private var forgetting: ForgetRequest?
    #if !os(macOS)
        @State private var navigationPath: [String] = []
    #endif

    var body: some View {
        Group {
            #if os(macOS)
                macLayout
            #else
                iOSLayout
            #endif
        }
        .task {
            await model.refreshLibrary()
            applyPendingFocusIfNeeded()
        }
        .onChange(of: model.libraryFocusEntryID) { _, _ in
            applyPendingFocusIfNeeded()
        }
        .sheet(item: $forgetting) { request in
            ForgetPreviewView(request: request) {
                selectedLineIndex = nil
                editingLineIndex = nil
                highlightedSourceID = nil
            }
        }
    }

    // MARK: Filtered notes

    private var coreNote: TopicNote? {
        guard let core = model.coreNote() else { return nil }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return core }
        if core.title.localizedCaseInsensitiveContains(query) || core.body.localizedCaseInsensitiveContains(query) {
            return core
        }
        return nil
    }

    private var filteredTopicNotes: [TopicNote] {
        let all = model.topicNotes()
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.body.localizedCaseInsensitiveContains(query)
        }
    }

    private var hasAnyNotes: Bool {
        model.coreNote() != nil || !model.topicNotes().isEmpty
    }

    // MARK: macOS three-column layout

    #if os(macOS)
        private var macLayout: some View {
            NavigationSplitView {
                macSidebar
                    .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
                    .toolbar {
                        ToolbarItem(placement: .navigation) { backButton }
                    }
            } content: {
                macDocumentColumn
                    .navigationSplitViewColumnWidth(min: 380, ideal: 520)
            } detail: {
                macSourcesColumn
                    .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
            }
            .onAppear {
                if selectedNoteID == nil {
                    selectedNoteID = model.coreNote()?.id ?? model.topicNotes().first?.id
                }
            }
            .onChange(of: model.notesRevision) { _, _ in
                if selectedNoteID == nil {
                    selectedNoteID = model.coreNote()?.id ?? model.topicNotes().first?.id
                }
            }
        }

        private var macSidebar: some View {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search notes…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(ZweiTheme.border, lineWidth: 1)
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if !hasAnyNotes {
                    ContentUnavailableView(
                        "Nothing in memory yet",
                        systemImage: "books.vertical",
                        description: Text("Zwei will write notes here from the Chat.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $selectedNoteID) {
                        if let core = coreNote {
                            Section("Pinned") {
                                SidebarNoteRow(note: core)
                                    .tag(core.id)
                            }
                        }

                        Section("Topic notes") {
                            if filteredTopicNotes.isEmpty {
                                Text(searchQuery.isEmpty ? "No topic notes yet." : "No matching notes.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(filteredTopicNotes) { note in
                                    SidebarNoteRow(note: note)
                                        .tag(note.id)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .onChange(of: selectedNoteID) { _, _ in
                        selectedLineIndex = nil
                        editingLineIndex = nil
                    }
                }

                Divider()
                WriterStatusFooter(status: model.writerStatus)
            }
            .background(ZweiTheme.sidebar)
            .navigationTitle("Memory")
        }

        @ViewBuilder
        private var macDocumentColumn: some View {
            if let note = activeMacNote {
                let links = model.noteLinks()
                let document = model.noteDocument(for: note, links: links)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        NoteHeaderView(
                            document: document,
                            onNavigateNote: { targetID in navigateMac(to: targetID) },
                            onForgetNote: document.canForget
                                ? { forgetting = ForgetRequest(target: .note(note.id)) } : nil
                        )

                        Divider()

                        NoteDocumentBodyView(
                            document: document,
                            selectedLineIndex: selectedLineIndex,
                            editingLineIndex: editingLineIndex,
                            onSelectLine: { index in
                                if selectedLineIndex == index {
                                    selectedLineIndex = nil
                                } else {
                                    selectedLineIndex = index
                                }
                            },
                            onStartEditing: { index in
                                selectedLineIndex = index
                                editingLineIndex = index
                            },
                            onSaveEdit: { index, newText in
                                try await saveLineEdit(note: note, lineIndex: index, newText: newText)
                            },
                            onCancelEdit: {
                                editingLineIndex = nil
                            },
                            onNavigateNote: { targetID in navigateMac(to: targetID) },
                            onSelectCitation: { lineIndex, entryID in
                                selectedLineIndex = lineIndex
                                highlightedSourceID = entryID
                            }
                        )
                    }
                    .frame(maxWidth: ZweiTheme.readingMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                }
                .background(ZweiTheme.canvas)
            } else {
                ContentUnavailableView(
                    hasAnyNotes ? "Select a note" : "Nothing in memory yet",
                    systemImage: "doc.text",
                    description: Text(
                        hasAnyNotes
                            ? "Choose Core or a Topic note from the sidebar."
                            : "Zwei will write notes here from the Chat."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ZweiTheme.canvas)
            }
        }

        @ViewBuilder
        private var macSourcesColumn: some View {
            if let note = activeMacNote {
                let links = model.noteLinks()
                let document = model.noteDocument(for: note, links: links)
                let selectedLine = selectedLineIndex.flatMap { idx in
                    document.lines.first { $0.index == idx }
                }
                let displayedSources = selectedLine.map { document.sources(for: $0) } ?? document.sources

                SourcesPaneView(
                    sources: displayedSources,
                    totalNoteSourceCount: document.sources.count,
                    isFilteredToLine: selectedLine != nil,
                    highlightedSourceID: highlightedSourceID,
                    onClearLineFilter: { selectedLineIndex = nil },
                    onShowInChat: { entryID in openChat(entryID) },
                    onForgetEntry: { entryID in forgetting = ForgetRequest(target: .entry(entryID)) },
                    onForgetLine: selectedLine.map { line in
                        { forgetting = ForgetRequest(target: .line(noteID: note.id, lineIndex: line.index)) }
                    }
                )
                .background(ZweiTheme.sidebar)
            } else {
                ContentUnavailableView(
                    "Sources",
                    systemImage: "quote.opening",
                    description: Text("Citations for the open note appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ZweiTheme.sidebar)
            }
        }

        private var activeMacNote: TopicNote? {
            guard let id = selectedNoteID else { return nil }
            return model.note(named: id)
        }

        private func navigateMac(to noteID: String) {
            selectedNoteID = noteID
            selectedLineIndex = nil
            editingLineIndex = nil
        }
    #endif

    // MARK: iOS list → note → line sheet layout

    #if !os(macOS)
        private var iOSLayout: some View {
            NavigationStack(path: $navigationPath) {
                VStack(spacing: 0) {
                    if !hasAnyNotes {
                        ContentUnavailableView(
                            "Nothing in memory yet",
                            systemImage: "books.vertical",
                            description: Text("Zwei will write notes here from the Chat.")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        WriterStatusFooter(status: model.writerStatus)
                    } else {
                        List {
                            if let core = coreNote {
                                Section {
                                    NavigationLink(value: core.id) {
                                        CoreCardRow(note: core)
                                    }
                                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                    .listRowBackground(Color.clear)
                                }
                            }

                            Section("Topic notes") {
                                if filteredTopicNotes.isEmpty {
                                    Text(searchQuery.isEmpty ? "No topic notes yet." : "No matching notes.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else {
                                    ForEach(filteredTopicNotes) { note in
                                        NavigationLink(value: note.id) {
                                            TopicNoteListRow(note: note)
                                        }
                                    }
                                }
                            }

                            Section {
                                WriterStatusFooter(status: model.writerStatus)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                                    .listRowBackground(Color.clear)
                            }
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .background(ZweiTheme.canvas)
                    }
                }
                .background(ZweiTheme.canvas)
                .navigationTitle("Memory")
                .searchable(text: $searchQuery, prompt: "Search notes")
                .toolbar {
                    if navigationPath.isEmpty {
                        ToolbarItem(placement: .topBarLeading) { backButton }
                    }
                }
                .navigationDestination(for: String.self) { noteID in
                    iOSNoteDetailView(
                        noteID: noteID,
                        highlightedSourceID: highlightedSourceID,
                        onNavigateNote: { targetID in navigationPath.append(targetID) },
                        onShowInChat: { entryID in openChat(entryID) },
                        onSaveEdit: { note, lineIndex, newText in
                            try await saveLineEdit(note: note, lineIndex: lineIndex, newText: newText)
                        }
                    )
                }
            }
        }
    #endif

    // MARK: Shared actions

    private func saveLineEdit(note: TopicNote, lineIndex: Int, newText: String) async throws {
        _ = try await model.editNoteLine(note: note, lineIndex: lineIndex, newText: newText)
        editingLineIndex = nil
    }

    private func applyPendingFocusIfNeeded() {
        guard let focusID = model.libraryFocusEntryID else { return }
        highlightedSourceID = focusID
        if let targetNoteID = model.noteID(citing: focusID) {
            #if os(macOS)
                selectedNoteID = targetNoteID
                selectedLineIndex = nil
                editingLineIndex = nil
            #else
                navigationPath = [targetNoteID]
            #endif
        }
        model.libraryFocusEntryID = nil
    }

    @ViewBuilder private var backButton: some View {
        if let onBack {
            Button(action: onBack) {
                Label(backTitle, systemImage: "chevron.left")
            }
            .accessibilityLabel("Back to \(backTitle)")
        }
    }
}

// MARK: - Sidebar & List Rows

/// Mac sidebar row for Core or a Topic note: title, line count, last update, and compact meter on Core.
private struct SidebarNoteRow: View {
    let note: TopicNote

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if note.isCore {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(ZweiTheme.accent)
                }
                Text(note.title)
                    .font(.callout.weight(note.isCore ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                Text(lineCountLabel(note.contentLineCount))
                Text("·")
                Text(note.updatedAt, format: .relative(presentation: .named))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            if note.isCore {
                CoreSizeMeter(characterCount: note.body.count, limit: TopicNote.coreCharacterLimit, compact: true)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// iOS pinned Core card at the top of the Library list.
private struct CoreCardRow: View {
    let note: TopicNote

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.accent)
                Text(note.title)
                    .font(.headline)
                Spacer()
                Text(lineCountLabel(note.contentLineCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !note.summary.isEmpty {
                Text(note.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            CoreSizeMeter(characterCount: note.body.count, limit: TopicNote.coreCharacterLimit, compact: false)

            Text("Updated \(note.updatedAt.formatted(.relative(presentation: .named)))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ZweiTheme.border, lineWidth: 1)
        )
    }
}

/// iOS list row for a regular Topic note.
private struct TopicNoteListRow: View {
    let note: TopicNote

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(note.title)
                .font(.body.weight(.medium))
                .lineLimit(1)
            if !note.summary.isEmpty {
                Text(note.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(lineCountLabel(note.contentLineCount))
                Text("·")
                Text(note.updatedAt, format: .relative(presentation: .named))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// Core's character-budget size meter (2,000-character limit).
struct CoreSizeMeter: View {
    let characterCount: Int
    let limit: Int
    var compact: Bool = false

    private var fraction: Double {
        guard limit > 0 else { return 0 }
        return min(1.0, Double(characterCount) / Double(limit))
    }

    private var tint: Color {
        if characterCount >= limit { return .red }
        if fraction >= 0.85 { return ZweiTheme.p2 }
        return ZweiTheme.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            ProgressView(value: fraction)
                .tint(tint)
                .controlSize(.small)
            HStack {
                Text("\(characterCount.formatted()) / \(limit.formatted()) characters")
                    .font(compact ? .caption2 : .caption)
                    .foregroundStyle(characterCount >= limit ? Color.red : Color.secondary)
                    .monospacedDigit()
                if !compact {
                    Spacer()
                    Text("Always in context")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Core size: \(characterCount) of \(limit) characters")
    }
}

/// Writer health/status footer pinned at the foot of the Library list (§2.7, §8 Library 3).
struct WriterStatusFooter: View {
    let status: WriterStatus

    var body: some View {
        HStack(spacing: 6) {
            if status.isFailing {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text(status.formatted())
                .font(.footnote)
                .foregroundStyle(status.isFailing ? Color.red : Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 14)
    }
}

func lineCountLabel(_ count: Int) -> String {
    count == 1 ? "1 line" : "\(count) lines"
}

func messageCountLabel(_ count: Int) -> String {
    count == 1 ? "1 message" : "\(count) messages"
}
