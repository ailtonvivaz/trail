import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `platformSetup` (global, state): what each platform needs before it has a device and the
    /// daemon's setup jobs (`PlatformSetupResponse` shape). Woken by the setup service at each
    /// detected change and job step (progress at most every 250 ms); never read on a timer.
    static func platformSetup(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "platformSetup",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.PlatformSetupResponse>(values: {
                SignaledObservationSource(
                    name: "platformSetup",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.platformSetup.changes() },
                    read: {
                        DaemonPlatformSetupWire.response(
                            await application.platformSetup.snapshot(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
