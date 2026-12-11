import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let deviceDriversTopicName = "deviceDrivers"

    /// `deviceDrivers` (device, state, 1.77): who uses the device, the payload of
    /// `POST /v0/device-drivers` (`DeviceDriversResponse`). Recomputed at every lease acquired or
    /// released and when a client's 15 s grace ends; never reads the device or opens a Session.
    /// Every subscriber gets the same list (a client hides its own entry). Params: none.
    static func deviceDrivers(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: deviceDriversTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The deviceDrivers topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.DeviceDriversResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    let changes = await application.deviceDrivers.changes(for: deviceID)
                    for await snapshot in changes {
                        try Task.checkCancellation()
                        continuation.yield(DaemonWireMapper.deviceDrivers(
                            snapshot.drivers,
                            controller: snapshot.controller,
                            deviceID: deviceID
                        ))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }
}
