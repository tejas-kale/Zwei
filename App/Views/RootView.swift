import SwiftUI
import ZweiDomain

/// The app's one Chat, with Settings beside it on iPhone. A stub until Chat, Library and Settings land.
struct RootView: View {
    @Environment(AppModel.self) private var model
    #if os(iOS)
        @State private var showingSettings = false
    #endif

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Group {
                if let chat = model.chat {
                    ChatView(chat: chat)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ZweiTheme.canvas)
                }
            }
            #if os(iOS)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                    }
                }
                .sheet(isPresented: $showingSettings) {
                    NavigationStack { SettingsView() }
                        .environment(model)
                }
            #endif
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
