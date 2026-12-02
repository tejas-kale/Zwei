import SwiftUI
import ZweiDomain

/// The Chat's "Search or go to date" palette (§8 Chat 7): accepts free words (FTS5), plain-word dates ("14 sep",
/// "yesterday", "last friday"), `brain:lite|hydrogen|neon` and `from:"Workflow name"`, combined with AND, with live
/// suggestions. Pressing Enter or tapping a result jumps to it and loads a window around it.
struct PaletteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var queryText = ""
    @State private var selectedIndex = 0
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        let workflows = model.knownWorkflowNames()
        let suggestions = PaletteSuggester.suggestions(for: queryText, knownWorkflows: workflows)
        let search = model.searchPalette(queryText)

        VStack(spacing: 0) {
            searchBar(results: search.results)
            Divider().overlay(ZweiTheme.border)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !suggestions.isEmpty {
                        sectionHeader("Suggestions")
                        ForEach(suggestions) { suggestion in
                            Button {
                                queryText = suggestion.completion
                                selectedIndex = 0
                                isFieldFocused = true
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "sparkle.magnifyingglass")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18)
                                    Text(suggestion.title)
                                        .font(.callout.monospaced())
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 8)
                                    Text(suggestion.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !search.query.isEmpty {
                        if let first = search.results.first, first.isNearestDayFallback, let matchedDay = first.matchedDay {
                            sectionHeader(
                                "Nearest day with entries · \(matchedDay.formatted(.dateTime.day().month(.abbreviated).year()))"
                            )
                        } else {
                            sectionHeader(search.results.isEmpty ? "No matches" : "Results (\(search.results.count))")
                        }

                        if search.results.isEmpty {
                            Text("Try different words, a date like \"14 sep\" or \"last friday\", brain:neon, or from:\"Workflow\".")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                        } else {
                            ForEach(Array(search.results.enumerated()), id: \.element.id) { index, result in
                                Button {
                                    jump(to: result)
                                } label: {
                                    PaletteResultRow(result: result, isSelected: index == selectedIndex)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .background(ZweiTheme.canvas)
        #if os(macOS)
            .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 440)
        #endif
        .onAppear { isFieldFocused = true }
        .onChange(of: queryText) { selectedIndex = 0 }
        .onKeyPress(.downArrow) {
            guard !search.results.isEmpty else { return .ignored }
            selectedIndex = min(selectedIndex + 1, search.results.count - 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !search.results.isEmpty else { return .ignored }
            selectedIndex = max(selectedIndex - 1, 0)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func searchBar(results: [PaletteResult]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search or go to date…", text: $queryText)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($isFieldFocused)
                .submitLabel(.go)
                .onSubmit {
                    guard !results.isEmpty else { return }
                    let target = results[min(selectedIndex, results.count - 1)]
                    jump(to: target)
                }
            if !queryText.isEmpty {
                Button {
                    queryText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            Button("Close") { dismiss() }
                .buttonStyle(.borderless)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(ZweiTheme.surface)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func jump(to result: PaletteResult) {
        model.jump(to: result.entry.id)
        dismiss()
    }
}

private struct PaletteResultRow: View {
    let result: PaletteResult
    let isSelected: Bool

    var body: some View {
        let entry = result.entry
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                kindBadge(for: entry)
                if let workflow = entry.workflowName, !workflow.isEmpty {
                    Text(workflow)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ZweiTheme.accent)
                }
                Spacer(minLength: 8)
                Text(entry.writtenAt.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(snippet(for: entry))
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? ZweiTheme.accent.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func kindBadge(for entry: SourceEntry) -> some View {
        switch entry.kind {
        case .message:
            Text("You")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        case .reply:
            HStack(spacing: 4) {
                if let brain = entry.author?.brain {
                    Circle()
                        .fill(ZweiTheme.brainColor(brain))
                        .frame(width: 7, height: 7)
                    Text(brain.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Zwei")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        case .post:
            Text("Post")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ZweiTheme.accent)
        case .toolCall, .item:
            Text(entry.item?.title ?? entry.toolCall?.toolName ?? "Tool")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        default:
            Text(entry.kind.rawValue)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func snippet(for entry: SourceEntry) -> String {
        let raw = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty { return raw }
        if let title = entry.item?.title, !title.isEmpty { return title }
        return "(Empty entry)"
    }
}
