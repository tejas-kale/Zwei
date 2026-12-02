import SwiftUI

/// The Library: Zwei's memory (Core and Topic notes). Empty until the Writer lands.
struct LibraryView: View {
    var body: some View {
        ContentUnavailableView(
            "Nothing in memory yet",
            systemImage: "books.vertical",
            description: Text("Zwei will write notes here from the Chat."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ZweiTheme.canvas)
            .navigationTitle("Library")
    }
}
