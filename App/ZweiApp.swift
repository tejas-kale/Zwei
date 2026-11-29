import SwiftUI

@main
struct ZweiApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.start { try AppModel.liveConfiguration() } }
        }
    }
}
