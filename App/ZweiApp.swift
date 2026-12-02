import SwiftUI

@main
struct ZweiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel()

    init() {
        MemoryBackgroundTask.register {
            await AppModel.runBackgroundMemoryWriter()
        }
    }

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
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .background {
                        MemoryBackgroundTask.schedule()
                    }
                }
        }
    }
}
