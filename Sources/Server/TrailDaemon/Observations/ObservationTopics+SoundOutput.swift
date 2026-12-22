import TrailAPITypes
import TrailRuntime

extension ObservationTopicRegistry {
    /// `soundOutput` (device, state): where the device plays, why it is silent and its level. The device is
    /// listened to only while someone subscribes; subscribing never asks for a permission.
    static func soundOutput(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "soundOutput", topicClass: .state, scope: .device) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The soundOutput topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.SoundOutputState> {
                Self.relay(bufferingNewest: true) { continuation in
                    for await state in await application.soundOutputs.changes(deviceID: deviceID) {
                        try Task.checkCancellation()
                        continuation.yield(DaemonWireMapper.soundOutput(state))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }
}
