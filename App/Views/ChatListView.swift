import SwiftUI
import ZweiDomain
import ZweiEngine

/// The chat list, newest first, with new chat, rename and delete.
struct ChatListView: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: ChatID?
    @State private var renaming: ChatSummary?
    @State private var newTitle = ""
    @State private var showingAcknowledgements = false
    @State private var showingSettings = false

    var body: some View {
        List(selection: $selection) {
            ForEach(model.chats) { chat in
                NavigationLink(value: chat.id) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if chat.tier == .p2 {
                                Image(systemName: "lock.shield").foregroundStyle(.orange).accessibilityLabel("P2")
                            }
                            Text(chat.title).lineLimit(1)
                        }
                        Text(chat.updatedAt, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contextMenu {
                    Button("Rename", systemImage: "pencil") { beginRename(chat) }
                    Button("Delete", systemImage: "trash", role: .destructive) { delete(chat.id) }
                }
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { delete(chat.id) }
                    Button("Rename", systemImage: "pencil") { beginRename(chat) }
                }
            }
        }
        .navigationTitle("Zwei")
        .safeAreaInset(edge: .bottom) {
            HStack {
                MacReachabilityBadge(status: model.macReachability)
                Spacer()
                Button("Check", systemImage: "arrow.clockwise") {
                    Task { await model.checkMacReachability() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(!model.isReady || model.macReachability == .notConfigured)
                .accessibilityLabel("Check Mac reachability")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New chat", systemImage: "square.and.pencil") {
                    Task { if let chat = await model.newChat() { selection = chat } }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!model.isReady)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Settings", systemImage: "gearshape") { showingSettings = true }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Acknowledgements", systemImage: "info.circle") { showingAcknowledgements = true }
            }
        }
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
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView()
                    .toolbar { Button("Done") { showingSettings = false } }
            }
            #if os(macOS)
                .frame(minWidth: 480, minHeight: 520)
            #endif
        }
        .sheet(isPresented: $showingAcknowledgements) {
            NavigationStack {
                ScrollView {
                    Text(ChatEngine.thirdPartyNotices)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("Acknowledgements")
                .toolbar { Button("Done") { showingAcknowledgements = false } }
            }
        }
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
