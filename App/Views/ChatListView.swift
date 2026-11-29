import SwiftUI
import ZweiDomain
import ZweiEngine

/// Warm Claude-inspired sidebar: clean Recent list and a compact Setup + Mac footer.
struct ChatListView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
        @Environment(\.openSettings) private var openSettings
    #endif
    @Binding var selection: ChatID?
    @Binding var columnVisibility: NavigationSplitViewVisibility
    @State private var renaming: ChatSummary?
    @State private var newTitle = ""
    #if os(iOS)
        @State private var showingSettings = false
    #endif

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                if !model.chats.isEmpty {
                    Section {
                        ForEach(model.chats) { chat in
                            NavigationLink(value: chat.id) {
                                HStack(spacing: 6) {
                                    Text(chat.title)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if chat.tier == .p2 {
                                        Text("P2")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(ZweiTheme.p2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(ZweiTheme.p2.opacity(0.14), in: .capsule)
                                            .accessibilityLabel("Sensitive P2 chat")
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .listRowBackground(
                                selection == chat.id
                                    ? RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(ZweiTheme.userBubble)
                                    : nil
                            )
                            .contextMenu {
                                Button("Rename", systemImage: "pencil") { beginRename(chat) }
                                Button("Delete", systemImage: "trash", role: .destructive) { delete(chat.id) }
                            }
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) { delete(chat.id) }
                                Button("Rename", systemImage: "pencil") { beginRename(chat) }
                            }
                        }
                    } header: {
                        Text("Recent")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider().overlay(ZweiTheme.border)

            HStack(spacing: 8) {
                Button {
                    showSettings()
                } label: {
                    SetupIndicator(gapCount: model.missingSetup.count)
                }
                .buttonStyle(.plain)

                Spacer()

                MacReachabilityBadge(status: model.macReachability)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ZweiTheme.sidebar)
        }
        .background(ZweiTheme.sidebar)
        .navigationTitle("Zwei")
        #if os(macOS)
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Hide Sidebar", systemImage: "sidebar.left") {
                        withAnimation {
                            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                        }
                    }
                    .help("Hide Sidebar")

                    Button("New Chat", systemImage: "square.and.pencil") {
                        Task { if let chat = await model.newChat() { selection = chat } }
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(!model.isReady)
                    .help("New Chat")
                }
            }
        #else
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Chat", systemImage: "square.and.pencil") {
                        Task { if let chat = await model.newChat() { selection = chat } }
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(!model.isReady)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Settings", systemImage: "gearshape") { showSettings() }
                }
            }
        #endif
        .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $newTitle)
            Button("Rename") {
                if let chat = renaming, !newTitle.trimmingCharacters(in: .whitespaces).isEmpty {
                    model.rename(chat.id, to: newTitle)
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        #if os(iOS)
            .sheet(isPresented: $showingSettings) {
                NavigationStack {
                    SettingsView()
                        .toolbar { Button("Done") { showingSettings = false } }
                }
                .tint(ZweiTheme.accent)
            }
        #endif
    }

    private func showSettings() {
        #if os(macOS)
            openSettings()
        #else
            showingSettings = true
        #endif
    }

    private func beginRename(_ chat: ChatSummary) {
        newTitle = chat.title
        renaming = chat
    }

    private func delete(_ chat: ChatID) {
        if selection == chat { selection = nil }
        model.delete(chat)
    }
}
