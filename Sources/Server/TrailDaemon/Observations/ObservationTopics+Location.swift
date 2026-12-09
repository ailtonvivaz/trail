import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    static let locationTripTopicName = "locationTrip"
    static let locationTripPathTopicName = "locationTripPath"

    /// `locationTrip` (device, state): the device's Location trip, the payload of
    /// the trip read route (`LocationTripStatusResponse`). The trip player publishes every
    /// status it takes (routing while the daemon traces the road, start, each one-second step,
    /// pause, resume, configure, stop, completion, failure) as it takes it; nothing is read on a
    /// timer. One trip per device: a teleport, a clear or a new trip from any client ends the
    /// running one. `idle` until the device's first
    /// trip since the daemon started; a finished trip stays in its terminal phase until the
    /// next one starts. Params: none.
    static func locationTrip(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: locationTripTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The locationTrip topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.LocationTripStatusResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    let states = application.locationTripStates
                    let changes = states.changes(for: deviceID)
                    if states.latest(for: deviceID) == nil {
                        continuation.yield(try Self.locationTripValue(
                            LocationTripStatus(phase: .idle),
                            deviceID: deviceID
                        ))
                    }
                    for await status in changes {
                        try Task.checkCancellation()
                        continuation.yield(try Self.locationTripValue(status, deviceID: deviceID))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    private static func locationTripValue(
        _ status: LocationTripStatus,
        deviceID: DeviceID
    ) throws -> Components.Schemas.LocationTripStatusResponse {
        try DaemonWireMapper.locationTrip(
            deviceID: deviceID,
            status: status,
            correlationID: "observation",
            protocolVersion: .current
        )
    }

    /// `locationTripPath` (device, state): the road of the device's trip
    /// (`LocationTripPathResponse`: `pathRevision`, up to 5000 simplified points, destination).
    /// Published once per trip, not on every one-second step: the `locationTrip` status repeats
    /// `pathRevision` and a client draws the road when the two match. Snapshot on subscribe, then
    /// each change; revision 0 with no points until the device's first trip and after a teleport or
    /// clear. A stopped or finished trip keeps its road until the next one. Params: none.
    static func locationTripPath(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: locationTripPathTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The locationTripPath topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.LocationTripPathResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    let states = application.locationTripPathStates
                    let changes = states.changes(for: deviceID)
                    if states.latest(for: deviceID) == nil {
                        continuation.yield(try Self.locationTripPathValue(.empty, deviceID: deviceID))
                    }
                    for await state in changes {
                        try Task.checkCancellation()
                        continuation.yield(try Self.locationTripPathValue(state, deviceID: deviceID))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    private static func locationTripPathValue(
        _ state: DaemonLocationTripPathState,
        deviceID: DeviceID
    ) throws -> Components.Schemas.LocationTripPathResponse {
        try DaemonWireMapper.locationTripPath(
            deviceID: deviceID,
            state: state,
            correlationID: "observation",
            protocolVersion: .current
        )
    }
}
