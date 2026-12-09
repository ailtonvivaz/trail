import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `quitSettings` (global, state): what quitting does (`QuitSettingsResponse` shape). Pushed by
    /// the store at each change from any surface; never read on a timer.
    static func quitSettings(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "quitSettings",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.QuitSettingsResponse>(values: {
                SignaledObservationSource(
                    name: "quitSettings",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.quitSettings.changes() },
                    read: {
                        DaemonQuitSettingsWire.response(
                            await application.quitSettings.settings(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
