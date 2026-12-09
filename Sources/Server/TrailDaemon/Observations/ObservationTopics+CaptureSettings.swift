import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `captureSettings` (global, state): the capture settings and the System Audio permission (`CaptureSettings` shape). Pushed by
    /// the store at each change from any surface; never read on a timer.
    static func captureSettings(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "captureSettings",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.CaptureSettings>(values: {
                SignaledObservationSource(
                    name: "captureSettings",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.captureSettings.changes() },
                    read: {
                        DaemonCaptureSettingsWire.response(
                            await application.captureSettings.state(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
