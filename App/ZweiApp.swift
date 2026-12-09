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
        @State private var menuTime = Date()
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
        #if os(macOS)
            WindowGroup(id: Self.mainWindowID, for: String.self) { _ in
                mainWindowContent
            } defaultValue: {
                Self.mainWindowID
            }
            Settings {
                MacSettingsView()
                    .tint(ZweiTheme.accent)
                    .environment(model)
            }
            MenuBarExtra {
                StatusMenu(model: model, now: menuTime, openMainWindow: showMainWindow)
            } label: {
                // The label is drawn even when there is no window, including at a login launch.
                Label {
                    Text(model.needsYouCount > 0 ? "\(model.needsYouCount)" : "")
                } icon: {
                    Image("MenuBarMark").renderingMode(.template)
                }
                .onReceive(NotificationCenter.default.publisher(for: PostAlerts.openMainWindow)) { _ in
                    showMainWindow()
                }
                .task { await startModel() }
                .task {
                    while !Task.isCancelled {
                        menuTime = Date()
                        model.refreshLoginItemStatus()
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
            }
            .menuBarExtraStyle(.menu)
        #else
            WindowGroup(id: Self.mainWindowID) { mainWindowContent }
        #endif
    }

    private var mainWindowContent: some View {
        RootView()
            .tint(ZweiTheme.accent)
            .environment(model)
            .task { await startModel() }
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
                if newPhase == .active {
                    Task { await model.returnedToFront() }
                } else {
                    model.leftFront()
                }
                if newPhase == .background {
                    BackgroundProcessingTask.memoryWriter.schedule()
                    model.bookWorkflowBackgroundTask()
                    model.enteredBackground()
                } else if newPhase == .active {
                    #if os(macOS)
                        model.refreshLoginItemStatus()
                    #endif
                    Task { await PostAlerts.register() }
                    model.refreshRemindersAccess()
                    model.catchUpWorkflows(checkWatches: true)
                }
            }
            #if os(macOS)
                // On the Mac the scene stays active while another app is in front, so follow the app instead.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    model.leftFront()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await model.returnedToFront() }
                }
            #endif
    }

    private func startModel() async {
        await model.start(
            source: { try AppModel.liveSource() },
            configuration: { source, key in model.liveConfiguration(source: source, geminiKey: key) })
    }

    #if os(macOS)
        private func showMainWindow() {
            NSApp.activate()
            openWindow(id: Self.mainWindowID, value: Self.mainWindowID)
        }
    #endif

    static let mainWindowID = PostAlerts.chatWindowID
}
