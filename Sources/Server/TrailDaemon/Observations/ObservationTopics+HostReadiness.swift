import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `hostReadiness` (global, state): the Doctor's `HostReadinessResponse`, one value on subscribing
    /// and one at every change that can alter it (device catalog, holders, platform setup detection,
    /// adb local-network evidence, frame repair). Read again on a signal only; no timer and no safety
    /// interval. An unchanged reading is not pushed.
    static func hostReadiness(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "hostReadiness",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.HostReadinessResponse>(values: {
                SignaledObservationSource(
                    name: "hostReadiness",
                    safetyInterval: nil,
                    debounce: .milliseconds(150),
                    signals: { application.hostReadinessChanges() },
                    read: {
                        DaemonWireMapper.hostReadiness(
                            try await application.hostReadiness(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
