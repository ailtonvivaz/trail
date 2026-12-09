import Foundation
import ServiceManagement

/// macOS Login Items integration (`SMAppService.mainApp`), isolated behind a protocol for tests.
protocol DesktopLaunchAtLoginServicing: Sendable {
    func status() -> DesktopLaunchAtLoginStatus
    func setEnabled(_ enabled: Bool) throws
    @MainActor func openLoginItemsSettings()
}

struct SystemLaunchAtLoginService: DesktopLaunchAtLoginServicing {
    func status() -> DesktopLaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            .enabled
        case .requiresApproval:
            .requiresApproval
        case .notRegistered:
            .disabled
        case .notFound:
            .unavailable
        @unknown default:
            .unavailable
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    @MainActor
    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
