import Foundation
import TrailCoreAPI

public extension TrailObservationTopic where Value == TrailObservedReading<DeviceRotationLockResult> {
    /// The device's own "rotate automatically" setting, a snapshot on subscribing
    /// and every change after it (the Settings app, a quick setting, another tool, Trail's own
    /// change): no poll on the client. A device without a rotation lock (simulator, emulator,
    /// iPhone) is an unavailable reading.
    static func deviceRotationLock(
        deviceID: String
    ) -> TrailObservationTopic<TrailObservedReading<DeviceRotationLockResult>> {
        reading(
            name: "rotationLock",
            deviceID: deviceID,
            wire: Components.Schemas.DeviceRotationLockResponse.self
        ) { try GeneratedModelMapper.deviceRotationLock($0) }
    }
}
