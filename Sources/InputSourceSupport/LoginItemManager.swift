// Adapted from vchewing-input-helper @ 43779320 (MIT). See Resources/Licenses/VChewingGuard.txt.
import ServiceManagement

enum LoginItemState: String {
    case enabled = "Enabled"
    case pendingApproval = "Pending Approval"
    case off = "Off"
}

enum LoginItemManager {
    static var service: SMAppService { SMAppService.mainApp }

    // A status emission must not mix the description and registration flag
    // from two different Service Management reads.
    static var snapshot: (state: LoginItemState, description: String) {
        switch service.status {
        case .enabled: (.enabled, LoginItemState.enabled.rawValue)
        case .requiresApproval: (.pendingApproval, LoginItemState.pendingApproval.rawValue)
        case .notRegistered: (.off, LoginItemState.off.rawValue)
        case .notFound: (.off, "Off（找不到此 App 的登入項目）")
        @unknown default: (.off, "Off（未知狀態）")
        }
    }

    static var state: LoginItemState { snapshot.state }
    static var isEnabled: Bool { state == .enabled }
    static var isRegistered: Bool { state != .off }
    static var requiresApproval: Bool { state == .pendingApproval }
    static var statusDescription: String { snapshot.description }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            guard state == .off else { return }
            try service.register()
        } else {
            guard state != .off else { return }
            try service.unregister()
        }
        FileLogger.shared.log("Login item \(enabled ? "enabled" : "disabled"): \(statusDescription)")
    }
}
