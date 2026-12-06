#if os(macOS)
import AppKit
import ServiceManagement
import SwiftUI
import ZweiDomain

struct StatusMenu: View {
    @Environment(\.openSettings) private var openSettings
    let model: AppModel
    let now: Date
    let openMainWindow: () -> Void

    var body: some View {
        let needsYou = model.menuNeedsYou
        let activity = model.menuWorkflowActivity(at: now)
        let loginStatus = model.loginItemStatus

        Text("Needs you")
        if needsYou.items.isEmpty {
            Text("Nothing needs you")
        }
        ForEach(needsYou.visibleItems) { item in
            Button(item.label(at: now)) { openChat(at: item.entryID) }
        }
        if needsYou.moreCount > 0 {
            Button("+\(needsYou.moreCount) more") {
                model.showChat()
                openMainWindow()
            }
        }

        Divider()
        if activity != nil || loginStatus == .requiresApproval || loginStatus == .notFound {
            workflowLine(activity)
            switch loginStatus {
            case .requiresApproval:
                Button("⚠ Allow Zwei in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            case .notFound:
                Text("⚠ \(loginStatus.summary)")
            case .enabled, .notRegistered, .unavailable:
                EmptyView()
            }
            Divider()
        }

        Button("Open Zwei", action: openMainWindow)
            .keyboardShortcut("o", modifiers: .command)
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",", modifiers: .command)
        Button("Quit Zwei") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    @ViewBuilder
    private func workflowLine(_ activity: MenuBarProjection.WorkflowActivity?) -> some View {
        switch activity {
        case .running(let name):
            Text("Running: \(name)…")
        case .failed(let name, let entryID):
            Button("Last Run failed: \(name)") { openChat(at: entryID) }
        case .next(let name, let date):
            Text("Next: \(name) at \(date.formatted(date: .omitted, time: .shortened))")
        case .watching(let count):
            Text(count == 1 ? "Watching: 1 Workflow" : "Watching: \(count) Workflows")
        case nil:
            EmptyView()
        }
    }

    private func openChat(at entryID: EntryID) {
        model.jump(to: entryID)
        openMainWindow()
    }
}
#endif
