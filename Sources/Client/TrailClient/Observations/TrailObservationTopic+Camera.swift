import Foundation
import TrailAPITypes

// MARK: - Camera and Location trip topics
//
// Both are pushed by their owner in the daemon (the Camera controller, the trip player) at each
// change it makes: nothing reads them on a timer.

public extension TrailObservationTopic where Value == TrailObservedReading<CameraRuntimeHealthResult> {
    /// The device's Camera state in the shape `cameraRuntimeHealth` returns, each time a Camera
    /// lifecycle operation (from any client) leaves the device in a new state. Unavailable when the
    /// first read could not run (no Camera on the device, device off) until the next operation.
    static func camera(deviceID: String) -> Self {
        Self.reading(
            name: "camera",
            deviceID: deviceID,
            wire: Components.Schemas.CameraRuntimeHealthResponse.self
        ) { try CameraGeneratedModelMapper.health($0) }
    }
}

public extension TrailObservationTopic where Value == LocationTripStatus {
    /// The device's Location trip as `locationTrip(deviceID:)` reads it, at every
    /// status the trip player takes (each one-second step included). `idle` until the device's
    /// first trip since the daemon started; a finished trip stays in its terminal phase
    /// until the next one starts.
    static func locationTrip(deviceID: String) -> Self {
        TrailObservationTopic(
            name: "locationTrip",
            deviceID: deviceID,
            wire: Components.Schemas.LocationTripStatusResponse.self
        ) { wire in
            // The generated response and the public status share one JSON shape, as the trip
            // read decodes it.
            try JSONDecoder().decode(LocationTripStatus.self, from: JSONEncoder().encode(wire))
        }
    }
}

public extension TrailObservationTopic where Value == LocationTripPath {
    /// The road of the device's trip, pushed once per trip (not on every step) and when a
    /// teleport or a clear ends it; `pathRevision` matches the `locationTrip` status's. Empty
    /// (revision 0, no points) until the device's first trip. A stopped or finished trip keeps
    /// its road until the next one.
    static func locationTripPath(deviceID: String) -> Self {
        TrailObservationTopic(
            name: "locationTripPath",
            deviceID: deviceID,
            wire: Components.Schemas.LocationTripPathResponse.self
        ) { wire in
            try JSONDecoder().decode(LocationTripPath.self, from: JSONEncoder().encode(wire))
        }
    }
}
