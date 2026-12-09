import Foundation
import TrailClient

/// What quitting does (`quit-settings`, topic `quitSettings`): one document in the
/// daemon, the same the CLI (`trail quit-settings`) and the MCP (`trail_quit_settings`) change.
protocol DesktopQuitSettingsServicing: Sendable {
    func observeQuitSettings() async -> AsyncThrowingStream<DesktopObserved<TrailQuitSettings>, any Error>
    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings
}

extension TrailDesktopService: DesktopQuitSettingsServicing {
    func observeQuitSettings() async -> AsyncThrowingStream<DesktopObserved<TrailQuitSettings>, any Error> {
        Self.desktopObservation(client.observe(.quitSettings), topic: "quitSettings") { $0 }
    }

    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings {
        try await client.changeQuitSettings(keepInMenuBar: keepInMenuBar, devicesOnQuit: devicesOnQuit)
    }
}
