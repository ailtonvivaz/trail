import Foundation
import TrailAPITypes

public extension TrailObservationTopic where Value == PhysicalDevicePairingList {
    /// Every pairing attempt of a physical device that is running or ended in the last minute
    ///, a snapshot on subscribing and one value per change: no poll on the client.
    /// The value carries no pairing code and no QR payload.
    static var devicePairings: TrailObservationTopic<PhysicalDevicePairingList> {
        TrailObservationTopic(
            name: "devicePairings",
            wire: Components.Schemas.PhysicalDevicePairingsResponse.self
        ) { try GeneratedModelMapper.physicalDevicePairingList($0) }
    }
}


public extension TrailObservationTopic where Value == Bool {
    /// A snapshot and changes to ADB's observed Local Network blockage.
    static var adbLocalNetworkBlocked: Self {
        TrailObservationTopic(name: "adbLocalNetworkBlocked", wire: Bool.self) { $0 }
    }

    /// A snapshot and changes to whether restarting the adb server from Trail would help: Local
    /// Network is blocked and the server was not started by this Trail.
    static var adbServerRestartOffered: Self {
        TrailObservationTopic(name: "adbServerRestartOffered", wire: Bool.self) { $0 }
    }
}
