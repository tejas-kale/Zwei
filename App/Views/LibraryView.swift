import SwiftUI

/// The Library: Zwei's memory (Core and Topic notes).
struct LibraryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ContentUnavailableView(
                "Nothing in memory yet",
                systemImage: "books.vertical",
                description: Text("Zwei will write notes here from the Chat."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(model.writerStatus.formatted())
                .font(.footnote)
                .foregroundStyle(model.writerStatus.isFailing ? Color.red : Color.secondary)
                .padding(.vertical, 8)
                .padding(.horizontal, 16)
        }
        .background(ZweiTheme.canvas)
        .navigationTitle("Library")
    }
}
