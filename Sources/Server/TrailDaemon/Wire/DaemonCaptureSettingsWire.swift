import Foundation
import TrailRuntime
import TrailAPITypes

/// Wire shape of `CaptureSettingsState` (`/v0/capture-settings`, topic `captureSettings`).
enum DaemonCaptureSettingsWire {
    static func response(
        _ state: CaptureSettingsState,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.CaptureSettings {
        .init(
            recordsDeviceSound: state.settings.recordsDeviceSound,
            soundReminderSuppressed: state.settings.soundReminderSuppressed,
            systemAudioPermission: permission(state.systemAudioPermission),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func permission(_ permission: SystemAudioPermission) -> Components.Schemas.SystemAudioPermission {
        switch permission {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        }
    }
}
