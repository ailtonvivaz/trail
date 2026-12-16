import Foundation
import TrailAPITypes
import TrailRuntime

extension ObservationTopicRegistry {
    /// `networkSharing` (global, state): the `GET /v0/network-sharing` shape, pushed by the service at each
    /// change; never read on a timer.
    static func networkSharing(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "networkSharing", topicClass: .state, scope: .global) { _, _ in
            StateObservationFeed<Components.Schemas.NetworkSharingStatus>(values: {
                SignaledObservationSource(
                    name: "networkSharing",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.networkSharing.changes() },
                    read: {
                        DaemonNetworkSharingWire.status(
                            try await application.networkSharing.snapshot(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
