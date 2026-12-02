import SwiftUI
import ZweiDomain

/// Chat is the main screen. Settings lives at the top left; Memory is a group inside Settings.
struct RootView: View {
    @Environment(AppModel.self) private var model
    private enum Place { case chat, settings, memory }
    @State private var place: Place = .chat
    @State private var memoryReturn: Place = .settings

    var body: some View {
        @Bindable var model = model
        Group {
            switch place {
            case .chat:
                NavigationStack {
                    if model.isReady {
                        ChatView(openSettings: { place = .settings }, openLibrary: { entryID in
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
                LibraryView(openChat: { entryID in
                    model.jump(to: entryID)
                    place = .chat
                })
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { place = memoryReturn } label: {
                            Label(memoryReturn == .chat ? "Chat" : "Settings", systemImage: "chevron.left")
                        }
                    }
                }
            }
        }
        .onChange(of: model.jumpRequest) { _, request in
            if request != nil { place = .chat }
        }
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
