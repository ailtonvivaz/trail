import TrailTools

/// The road of a device's trip as the `locationTripPath` topic publishes it: once per trip,
/// keyed by `pathRevision`, which the `locationTrip` status repeats while the trip plays.
/// `empty` (revision 0, no points) before the device's first trip and after a teleport or clear.
struct DaemonLocationTripPathState: Sendable, Equatable {
    let pathRevision: UInt64
    let points: [LocationCoordinates]
    let destination: LocationPlace?

    static let empty = DaemonLocationTripPathState(pathRevision: 0, points: [], destination: nil)
}
