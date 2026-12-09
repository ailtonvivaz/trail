import Foundation
import TrailRuntime
import TrailAPITypes

/// Wire shape of `QuitSettings` (`/v0/quit-settings`, topic `quitSettings`).
enum DaemonQuitSettingsWire {
    static func response(
        _ settings: QuitSettings,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.QuitSettingsResponse {
        .init(
            keepInMenuBar: settings.keepInMenuBar,
            devicesOnQuit: policy(settings.devicesOnQuit),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func policy(_ policy: QuitDevicesPolicy) -> Components.Schemas.QuitDevicesPolicy {
        switch policy {
        case .ask: .ask
        case .shutDown: .shutDown
        case .keepRunning: .keepRunning
        }
    }

    static func policy(_ policy: Components.Schemas.QuitDevicesPolicy) -> QuitDevicesPolicy {
        switch policy {
        case .ask: .ask
        case .shutDown: .shutDown
        case .keepRunning: .keepRunning
        }
    }
}
