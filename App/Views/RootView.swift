import SwiftUI
import ZweiDomain

/// Zwei's three places: Chat, Library (the memory screen) and Settings.
struct RootView: View {
    @Environment(AppModel.self) private var model

    enum Place: Hashable {
        case chat, library, settings
    }

    @State private var place: Place = .chat

    var body: some View {
        @Bindable var model = model
        TabView(selection: $place) {
            Tab("Chat", systemImage: "bubble.left.and.bubble.right", value: Place.chat) {
                NavigationStack {
                    if model.isReady {
                        ChatView(
                            openSettings: { place = .settings },
                            openLibrary: { entryID in
                                model.libraryFocusEntryID = entryID
                                place = .library
                            }
                        )
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ZweiTheme.canvas)
                    }
                }
            }
            Tab("Library", systemImage: "books.vertical", value: Place.library) {
                LibraryView(openChat: { entryID in
                    model.jump(to: entryID)
                    place = .chat
                })
            }
            Tab("Settings", systemImage: "gearshape", value: Place.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }
}

#Preview {
    RootView().environment(AppModel.preview())
}
