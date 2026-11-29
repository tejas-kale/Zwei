import SwiftUI

@main
struct ZweiApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(ZweiTheme.accent)
                .environment(model)
                .task { await model.start { try model.liveConfiguration() } }
                // Pick up other devices' changes while the app is in front.
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        await model.refresh()
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
        }
        #if os(macOS)
            Settings {
                NavigationStack {
                    SettingsView()
                }
                .tint(ZweiTheme.accent)
                .environment(model)
                .frame(minWidth: 560, minHeight: 600)
            }
        #endif
    }
}
