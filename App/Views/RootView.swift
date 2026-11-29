import SwiftUI
import ZweiDomain

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ChatID?

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            ChatListView(selection: $selection)
        } detail: {
            if let selection, model.chats.contains(where: { $0.id == selection }) {
                ChatView(chat: selection)
                    .id(selection)
            } else {
                ContentUnavailableView(
                    "No chat selected", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Start a new chat or pick one from the list."))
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
