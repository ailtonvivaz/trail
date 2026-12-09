import Foundation
import TrailCoreAPI

public extension TrailObservationTopic where Value == TrailObservedReading<DeviceFoldResult> {
    /// The fold of a foldable device (lit panel, hinge angle, pose), read by the daemon every
    /// 500 ms while observed. A device that is not foldable, or is off, is an unavailable reading.
    static func deviceFold(deviceID: String) -> TrailObservationTopic<TrailObservedReading<DeviceFoldResult>> {
        reading(
            name: "fold",
            deviceID: deviceID,
            wire: Components.Schemas.DeviceFoldResponse.self
        ) { try GeneratedModelMapper.deviceFold($0) }
    }
}
