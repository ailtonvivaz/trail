import Foundation
import TrailCoreAPI

public extension TrailObservationTopic where Value == PhysicalDevicePreferences {
    /// The daemon-wide settings of physical devices: a snapshot on subscribing and
    /// one value per change, whichever surface changed them.
    static var physicalDevicePreferences: TrailObservationTopic<PhysicalDevicePreferences> {
        TrailObservationTopic(
            name: "physicalDevicePreferences",
            wire: Components.Schemas.PhysicalDevicePreferencesResponse.self
        ) { GeneratedModelMapper.physicalDevicePreferences($0) }
    }
}
