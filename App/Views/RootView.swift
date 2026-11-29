import SwiftUI
import ZweiDomain

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ChatID?

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            ChatListView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            if let selection, model.chats.contains(where: { $0.id == selection }) {
                ChatView(chat: selection)
                    .id(selection)
            } else {
                welcomeView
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

    private var welcomeView: some View {
        VStack(spacing: 16) {
            Text("What’s on your mind?")
                .font(.system(size: 28, weight: .medium, design: .serif))
                .foregroundStyle(.primary)
            Text("Private by tier — on-device, your Mac, or zero-retention cloud.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task { if let chat = await model.newChat() { selection = chat } }
            } label: {
                Label("New chat", systemImage: "plus")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(ZweiTheme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!model.isReady)
            .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ZweiTheme.canvas)
    }
}

#Preview {
    RootView().environment(AppModel.preview())
}
