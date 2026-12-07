import SwiftUI
import ZweiDomain

/// One tool call's entry and the Item entries it returned.
struct ToolCallResults: Identifiable {
    let toolCall: SourceEntry?
    let items: [SourceEntry]

    var id: String { (toolCall ?? items.first).map { $0.id.description } ?? "" }
    var payloads: [ItemPayload] { items.compactMap(\.item) }
}

/// A Turn's connector tool calls above the reply, collapsed to one tappable line. While the Turn runs it is a ticker
/// naming the tool being called; afterwards it summarises the calls (service, query and count for a single call).
/// Tapping it opens every call's results in a pop-up: a preview per Item that expands to the stored full text, a link
/// to the Item at the service, and its attachments by name.
struct ToolCardView: View {
    let calls: [ToolCallResults]
    /// The tool being called now, while the Turn runs; nil once it has ended.
    var liveToolName: String? = nil
    let loadContent: (ItemVersionID) -> ItemContent?

    @State private var isShowingResults = false

    private var callsWithResults: [ToolCallResults] { calls.filter { !$0.payloads.isEmpty } }
    private var resultCount: Int { calls.reduce(0) { $0 + $1.payloads.count } }

    var body: some View {
        let withResults = callsWithResults
        if liveToolName != nil || !withResults.isEmpty {
            Button {
                if !withResults.isEmpty { isShowingResults = true }
            } label: {
                summaryLine(withResults: withResults)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ZweiTheme.border, lineWidth: 1)
            )
            .accessibilityHint(withResults.isEmpty ? "" : "Shows the results")
            .sheet(isPresented: $isShowingResults) {
                resultsSheet(withResults: withResults)
            }
        }
    }

    @ViewBuilder
    private func summaryLine(withResults: [ToolCallResults]) -> some View {
        if let liveToolName {
            let service = Self.service(forTool: liveToolName)
            line(
                icon: Self.iconName(forTool: liveToolName, service: service),
                title: "\(Self.cardTitle(toolName: liveToolName, service: service))…",
                subtitle: nil, trailing: resultCount > 0 ? Self.countLabel(count: resultCount, kind: nil) : nil,
                isLive: true, showsChevron: !withResults.isEmpty)
        } else if withResults.count == 1, let only = withResults.first {
            header(for: only, showsChevron: true)
        } else {
            let last = withResults.last
            let titles = withResults.reduce(into: [String]()) { titles, call in
                let title = Self.cardTitle(toolName: call.toolCall?.toolCall?.toolName, service: call.payloads.first?.service)
                if !titles.contains(title) { titles.append(title) }
            }
            line(
                icon: Self.iconName(for: last?.payloads.first?.service), title: "\(withResults.count) tool calls",
                subtitle: titles.joined(separator: ", "), trailing: Self.countLabel(count: resultCount, kind: nil),
                isLive: false, showsChevron: true)
        }
    }

    private func resultsSheet(withResults: [ToolCallResults]) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(withResults) { call in
                        VStack(alignment: .leading, spacing: 0) {
                            header(for: call, showsChevron: false)
                            Divider().overlay(ZweiTheme.border)
                            ForEach(Array(call.items.enumerated()), id: \.element.id) { index, entry in
                                if let item = entry.item {
                                    if index > 0 {
                                        Divider()
                                            .overlay(ZweiTheme.border)
                                            .padding(.horizontal, 12)
                                    }
                                    ItemRowView(item: item, loadContent: loadContent)
                                }
                            }
                        }
                        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ZweiTheme.border, lineWidth: 1)
                        )
                    }
                }
                .padding(16)
            }
            .navigationTitle(withResults.count == 1 ? sheetTitle(withResults[0]) : "Tool results")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { isShowingResults = false }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 520)
        #else
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        #endif
    }

    private func sheetTitle(_ call: ToolCallResults) -> String {
        Self.cardTitle(toolName: call.toolCall?.toolCall?.toolName, service: call.payloads.first?.service)
    }

    private func header(for call: ToolCallResults, showsChevron: Bool) -> some View {
        let payloads = call.payloads
        let service = payloads.first?.service
        return line(
            icon: Self.iconName(for: service),
            title: Self.cardTitle(toolName: call.toolCall?.toolCall?.toolName, service: service),
            subtitle: Self.cardSubtitle(arguments: call.toolCall?.toolCall?.arguments ?? [:]),
            trailing: Self.countLabel(count: payloads.count, kind: payloads.first?.kind),
            isLive: false, showsChevron: showsChevron)
    }

    private func line(
        icon: String, title: String, subtitle: String?, trailing: String?, isLive: Bool, showsChevron: Bool
    ) -> some View {
        HStack(spacing: 8) {
            if isLive {
                ProgressView()
                    .controlSize(.mini)
            }
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ZweiTheme.accent)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private static func service(forTool name: String) -> ItemService? {
        if name.hasPrefix("gmail_") { return .gmail }
        if name.hasPrefix("github_") { return .github }
        if name.hasPrefix("calendar_") { return .calendar }
        if name.hasPrefix("reminders_") { return .reminders }
        if name.contains("_x_") || name.hasPrefix("x_") { return .x }
        return nil
    }

    private static func iconName(forTool name: String?, service: ItemService?) -> String {
        if name == "google_search" || name == "read_url" { return "globe" }
        return iconName(for: service)
    }

    private static func iconName(for service: ItemService?) -> String {
        switch service {
        case .gmail?: "envelope"
        case .github?: "chevron.left.forwardslash.chevron.right"
        case .x?: "bubble.left.and.text.bubble.right"
        case .calendar?: "calendar"
        case .reminders?: "checklist"
        default: "wrench"
        }
    }

    private static func cardTitle(toolName: String?, service: ItemService?) -> String {
        switch toolName {
        case "gmail_search": "Gmail search"
        case "gmail_read_message": "Gmail message"
        case "gmail_read_thread": "Gmail thread"
        case "gmail_read_attachment": "Gmail attachment"
        case "github_list_repos": "GitHub repositories"
        case "github_search_issues": "GitHub search"
        case "github_get_issue": "GitHub item"
        case "github_search_commits": "GitHub commits"
        case "github_list_notifications": "GitHub notifications"
        case "search_x_posts": "X search"
        case "read_x_user_posts": "X posts"
        case "read_x_bookmarks": "X bookmarks"
        case "read_x_list_posts": "X list"
        case "calendar_list_events": "Calendar events"
        case "calendar_get_event": "Calendar event"
        case "reminders_list_lists": "Reminders lists"
        case "reminders_list": "Reminders"
        case "reminders_get": "Reminder"
        case "google_search": "Google Search"
        case "read_url": "Web page"
        default:
            switch service {
            case .gmail?: "Gmail"
            case .github?: "GitHub"
            case .x?: "X"
            case .calendar?: "Calendar"
            case .reminders?: "Reminders"
            default: toolName ?? "Tool result"
            }
        }
    }

    private static func cardSubtitle(arguments: [String: String]) -> String? {
        let preferredKeys = ["query", "url", "repo", "username", "list"]
        for key in preferredKeys {
            if let value = arguments[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                if key == "repo", let number = arguments["number"], !number.isEmpty {
                    return "\(value)#\(number)"
                }
                return value
            }
        }
        return nil
    }

    private static func countLabel(count: Int, kind: ItemKind?) -> String {
        let singular: String
        let plural: String
        switch kind {
        case .email?: (singular, plural) = ("email", "emails")
        case .pullRequest?: (singular, plural) = ("PR", "PRs")
        case .issue?: (singular, plural) = ("issue", "issues")
        case .repository?: (singular, plural) = ("repo", "repos")
        case .notification?: (singular, plural) = ("notification", "notifications")
        case .post?: (singular, plural) = ("post", "posts")
        case .list?: (singular, plural) = ("list", "lists")
        case .event?: (singular, plural) = ("event", "events")
        case .attachment?: (singular, plural) = ("attachment", "attachments")
        default: (singular, plural) = ("item", "items")
        }
        return count == 1 ? "1 \(singular)" : "\(count) \(plural)"
    }
}

private struct ItemRowView: View {
    let item: ItemPayload
    let loadContent: (ItemVersionID) -> ItemContent?

    @State private var isExpanded = false
    @State private var loadedContent: ItemContent?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(isExpanded ? nil : 2)
                Spacer(minLength: 4)
                if let url = item.url {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open at service")
                }
            }

            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(isExpanded ? nil : 1)
            }

            if isExpanded {
                expandedBody
            } else if !item.preview.isEmpty {
                Text(item.preview)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            if !item.attachments.isEmpty {
                attachmentsRow
            }

            if canExpand {
                Button {
                    toggleExpand()
                } label: {
                    Label(
                        isExpanded ? "Hide full text" : "Show full text",
                        systemImage: isExpanded ? "chevron.up" : "chevron.down"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ZweiTheme.accent)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var canExpand: Bool {
        item.fullTextBytes > item.preview.utf8.count || item.isTruncated || !item.details.isEmpty
    }

    @ViewBuilder
    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !item.details.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(item.details, id: \.self) { detail in
                        Text("\(detail.label): \(detail.value)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            if let content = loadedContent {
                Text(content.text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if content.isTruncated {
                    HStack(spacing: 6) {
                        Text("Cut at 256 KB")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                        if let url = item.url {
                            Link("Open original", destination: url)
                                .font(.caption2.weight(.medium))
                        }
                    }
                }
            } else if !item.preview.isEmpty {
                Text(item.preview)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
        }
    }

    private var attachmentsRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(item.attachments, id: \.self) { attachment in
                HStack(spacing: 5) {
                    Image(systemName: "paperclip")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(attachment.name)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                    if let bytes = attachment.sizeBytes {
                        Text("· \(Self.formatBytes(bytes))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func toggleExpand() {
        if !isExpanded && loadedContent == nil {
            loadedContent = loadContent(item.versionID)
        }
        withAnimation(.easeInOut(duration: 0.15)) {
            isExpanded.toggle()
        }
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }
}
