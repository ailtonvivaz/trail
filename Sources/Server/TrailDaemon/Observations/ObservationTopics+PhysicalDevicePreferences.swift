import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let physicalDevicePreferencesTopicName = "physicalDevicePreferences"

    /// `physicalDevicePreferences` (global, state, 1.93): the daemon-wide settings of physical
    /// devices (Wi-Fi on plug). A snapshot on subscribing, then one value per change, from whichever
    /// surface changed them; nothing is read on a timer.
    static func physicalDevicePreferences(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: physicalDevicePreferencesTopicName,
            topicClass: .state,
            scope: .global,
        ) { key, _ in
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.PhysicalDevicePreferencesResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    for await preferences in await application.physicalDevicePreferences.changes() {
                        try Task.checkCancellation()
                        continuation.yield(DaemonWireMapper.physicalDevicePreferences(
                            preferences,
                            correlationID: "observation",
                            protocolVersion: .current
                        ))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }
}
