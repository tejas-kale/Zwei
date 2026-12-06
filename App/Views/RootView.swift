import SwiftUI
import ZweiDomain

/// Chat is the main screen. Settings lives at the top left; Memory is a group inside Settings.
struct RootView: View {
    @Environment(AppModel.self) private var model
    private enum Place { case chat, settings, memory }
    @State private var place: Place = .chat
    @State private var memoryReturn: Place = .settings
    #if os(macOS)
        @Environment(\.openSettings) private var openSettingsWindow
    #endif

    /// On the Mac, Settings is the app's own Settings window; on iPhone it replaces the Chat.
    private func showSettings() {
        #if os(macOS)
            openSettingsWindow()
        #else
            place = .settings
        #endif
    }

    var body: some View {
        @Bindable var model = model
        Group {
            switch place {
            case .chat:
                NavigationStack {
                    if model.isReady {
                        ChatView(openSettings: showSettings, openMemory: {
                            memoryReturn = .chat
                            place = .memory
                        }, openLibrary: { entryID in
                            model.libraryFocusEntryID = entryID
                            memoryReturn = .chat
                            place = .memory
                        })
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ZweiTheme.canvas)
                    }
                }
            case .settings:
                NavigationStack {
                    SettingsView(openMemory: {
                        memoryReturn = .settings
                        place = .memory
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { place = .chat } label: { Label("Chat", systemImage: "chevron.left") }
                        }
                    }
                }
            case .memory:
                LibraryView(
                    openChat: { entryID in
                        model.jump(to: entryID)
                        place = .chat
                    },
                    backTitle: memoryReturn == .chat ? "Chat" : "Settings",
                    onBack: { place = memoryReturn })
            }
        }
        .onChange(of: model.jumpRequest) { _, request in
            if request != nil { place = .chat }
        }
        #if os(macOS)
            .onChange(of: model.openChatRequest) { place = .chat }
        #endif
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.lastError ?? "") }
    }
}

#Preview {
    RootView().environment(AppModel.preview())
}
