import SwiftUI

@main
struct ZweiApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(ZweiTheme.accent)
                .environment(model)
                .task {
                    await model.start(
                        source: { try AppModel.liveSource() },
                        configuration: { source, key in model.liveConfiguration(source: source, geminiKey: key) })
                }
        }
    }
}
