import SwiftUI
import ZweiDomain

/// One connector tool call above the reply, collapsed to a single tappable line (service, query, count). Tapping it
/// opens the results in a pop-up: a preview per Item that expands to the stored full text, a link to the Item at the
/// service, and its attachments by name.
struct ToolCardView: View {
    let toolCall: SourceEntry?
    let items: [SourceEntry]
    let loadContent: (ItemVersionID) -> ItemContent?

    @State private var isShowingResults = false

    var body: some View {
        let payloads = items.compactMap(\.item)
        if !payloads.isEmpty {
            Button {
                isShowingResults = true
            } label: {
                header(payloads: payloads, showsChevron: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ZweiTheme.border, lineWidth: 1)
            )
            .accessibilityHint("Shows the results")
            .sheet(isPresented: $isShowingResults) {
                resultsSheet(payloads: payloads)
            }
        }
    }

    private func resultsSheet(payloads: [ItemPayload]) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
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
                .padding(.vertical, 4)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    header(payloads: payloads, showsChevron: false)
                    Divider().overlay(ZweiTheme.border)
                }
                .background(.bar)
            }
            .navigationTitle(Self.cardTitle(toolName: toolCall?.toolCall?.toolName, service: payloads.first?.service))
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

    private func header(payloads: [ItemPayload], showsChevron: Bool) -> some View {
        let service = payloads.first?.service
        let title = Self.cardTitle(toolName: toolCall?.toolCall?.toolName, service: service)
        let query = Self.cardSubtitle(arguments: toolCall?.toolCall?.arguments ?? [:])
        let countLabel = Self.countLabel(count: payloads.count, kind: payloads.first?.kind)

        return HStack(spacing: 8) {
            Image(systemName: Self.iconName(for: service))
                .font(.caption.weight(.semibold))
                .foregroundStyle(ZweiTheme.accent)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if let query, !query.isEmpty {
                Text(query)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Text(countLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private static func iconName(for service: ItemService?) -> String {
        switch service {
        case .gmail?: "envelope"
        case .github?: "chevron.left.forwardslash.chevron.right"
        case .x?: "bubble.left.and.text.bubble.right"
        case .calendar?: "calendar"
        default: "wrench"
        }
    }

    private static func cardTitle(toolName: String?, service: ItemService?) -> String {
        switch toolName {
        case "gmail_search": "Gmail search"
        case "gmail_read_message": "Gmail message"
        case "gmail_read_thread": "Gmail thread"
        case "github_list_repos": "GitHub repositories"
        case "github_search_issues": "GitHub search"
        case "github_get_issue": "GitHub item"
        case "github_list_notifications": "GitHub notifications"
        case "search_x_posts": "X search"
        case "read_x_user_posts": "X posts"
        case "read_x_bookmarks": "X bookmarks"
        case "read_x_list_posts": "X list"
        case "calendar_list_events": "Calendar events"
        case "calendar_get_event": "Calendar event"
        default:
            switch service {
            case .gmail?: "Gmail"
            case .github?: "GitHub"
            case .x?: "X"
            case .calendar?: "Calendar"
            default: toolName ?? "Tool result"
            }
        }
    }

    private static func cardSubtitle(arguments: [String: String]) -> String? {
        let preferredKeys = ["query", "repo", "username", "list"]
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
