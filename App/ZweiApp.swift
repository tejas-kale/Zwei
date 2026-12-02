import SwiftUI

@main
struct ZweiApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(ZweiTheme.accent)
                .environment(model)
                .task { await model.start { try model.liveConfiguration() } }
        }
        #if os(macOS)
            Settings {
                SettingsView()
                    .tint(ZweiTheme.accent)
                    .environment(model)
            }
        #endif
    }
}
