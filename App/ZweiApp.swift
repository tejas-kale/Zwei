import SwiftUI
import UserNotifications

#if os(macOS)
    import AppKit

    /// Keeps Zwei running in the menu bar when its window closes, so Workflows run on schedule (§5.7).
    final class ZweiAppDelegate: NSObject, NSApplicationDelegate {
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    }
#endif

@main
struct ZweiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = {
        let local = LocalModelSetup.make()
        return AppModel(localModel: local?.runtime, localModelManager: local?.manager)
    }()
    #if os(macOS)
        @NSApplicationDelegateAdaptor(ZweiAppDelegate.self) private var appDelegate
        @Environment(\.openWindow) private var openWindow
    #endif

    init() {
        UNUserNotificationCenter.current().delegate = PostAlertDelegate.shared
        BackgroundProcessingTask.memoryWriter.register {
            await AppModel.runBackgroundMemoryWriter()
        }
        BackgroundProcessingTask.workflows.register {
            await AppModel.runBackgroundWorkflows()
        }
    }

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            RootView()
                .tint(ZweiTheme.accent)
                .environment(model)
                .task {
                    await model.start(
                        source: { try AppModel.liveSource() },
                        configuration: { source, key in model.liveConfiguration(source: source, geminiKey: key) })
                }
                // zwei:// links (a Reminder's link back to the Chat) open here, in the window already open.
                .onOpenURL { url in
                    #if os(macOS)
                        NSApp.activate()
                    #endif
                    model.open(url)
                }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onChange(of: scenePhase) { _, newPhase in
                    #if os(iOS)
                        PostAlerts.setPhoneForeground(newPhase == .active)
                    #endif
                    if newPhase == .background {
                        BackgroundProcessingTask.memoryWriter.schedule()
                        model.bookWorkflowBackgroundTask()
                        model.enteredBackground()
                    } else if newPhase == .active {
                        Task { await PostAlerts.register() }
                        model.refreshRemindersAccess()
                        model.catchUpWorkflows(checkWatches: true)
                    }
                }
        }
        #if os(macOS)
            Settings {
                MacSettingsView()
                    .tint(ZweiTheme.accent)
                    .environment(model)
            }
            MenuBarExtra {
                Button("Open Zwei") {
                    NSApp.activate()
                    openWindow(id: Self.mainWindowID)
                }
                Divider()
                Text(model.loginItemStatus.summary)
                Button("Quit Zwei") { NSApp.terminate(nil) }
            } label: {
                // The label is drawn at launch, window or not (a login launch may open none): start here too.
                Label {
                    Text(model.needsYouCount > 0 ? "\(model.needsYouCount)" : "")
                } icon: {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                }
                    .onReceive(NotificationCenter.default.publisher(for: PostAlerts.openMainWindow)) { _ in
                        openWindow(id: Self.mainWindowID)
                    }
                    .task {
                        await model.start(
                            source: { try AppModel.liveSource() },
                            configuration: { source, key in model.liveConfiguration(source: source, geminiKey: key) })
                    }
            }
        #endif
    }

    static let mainWindowID = "main"
}
