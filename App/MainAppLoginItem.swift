#if os(macOS)
    import ServiceManagement
    import ZweiEngine

    /// The Mac app itself as a login item (`SMAppService.mainApp`), so it starts at login and stays in the menu bar
    /// to run Workflows (§5.7).
    struct MainAppLoginItem: LoginItemService {
        var status: LoginItemStatus {
            switch SMAppService.mainApp.status {
            case .enabled: .enabled
            case .requiresApproval: .requiresApproval
            case .notFound: .notFound
            case .notRegistered: .notRegistered
            @unknown default: .notRegistered
            }
        }

        func register() throws { try SMAppService.mainApp.register() }
        func unregister() throws { try SMAppService.mainApp.unregister() }
    }
#endif
