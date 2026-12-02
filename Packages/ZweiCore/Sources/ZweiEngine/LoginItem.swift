import Foundation

/// The Mac app's login item status (`SMAppService.mainApp`), shown in Settings (§5.7).
public enum LoginItemStatus: String, Hashable, Sendable {
    case notRegistered
    case enabled
    /// Registered, but the user has to allow it in System Settings → General → Login Items.
    case requiresApproval
    /// The system cannot find the app (for example an unsigned build run from a build folder).
    case notFound
    /// Not a Mac: Workflows run on the Mac.
    case unavailable

    /// One line for Settings.
    public var summary: String {
        switch self {
        case .notRegistered: "Not set to open at login"
        case .enabled: "Opens at login and runs Workflows from the menu bar"
        case .requiresApproval: "Waiting for you to allow Zwei in System Settings → General → Login Items"
        case .notFound: "macOS cannot find this copy of Zwei to open at login"
        case .unavailable: "Workflows run on the Mac"
        }
    }
}

/// Registers and unregisters the app as a login item. The app wraps `SMAppService.mainApp`; tests use a fake.
public protocol LoginItemService: Sendable {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

/// Keeps the login item in step with the Workflows: registered while any exist, unregistered when none are left.
public enum LoginItemReconciler {
    @discardableResult
    public static func reconcile(_ service: any LoginItemService, workflowCount: Int) throws -> LoginItemStatus {
        let status = service.status
        if workflowCount > 0, status == .notRegistered || status == .notFound {
            try service.register()
        } else if workflowCount == 0, status == .enabled || status == .requiresApproval {
            try service.unregister()
        }
        return service.status
    }
}
