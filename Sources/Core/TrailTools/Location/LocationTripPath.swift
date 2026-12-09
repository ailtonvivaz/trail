import Foundation

/// What a trip follows: the road, how fast (the mode) and where it ends. Built by the trip planner
/// from a resolver's road. Never persisted: only the destination is remembered (as a recent).
public struct LocationTripPath: Hashable, Sendable {
    /// Simplified; `2 ... LocationPlacesLimits.maximumPointsPerTripPath` points.
    public let points: [LocationCoordinates]
    public let mode: LocationTravelMode
    public let destination: LocationPlace?
    public let distanceMeters: Double

    public init(
        points: [LocationCoordinates],
        mode: LocationTravelMode,
        destination: LocationPlace? = nil
    ) throws {
        guard points.count >= 2 else {
            throw LocationPlacesError.invalidValue(field: "points", reason: "a path requires at least two points")
        }
        guard points.count <= LocationPlacesLimits.maximumPointsPerTripPath else {
            throw LocationPlacesError.limitExceeded(
                resource: "path points",
                maximum: LocationPlacesLimits.maximumPointsPerTripPath
            )
        }
        for point in points {
            try LocationPlacesContract.validate(point)
        }
        self.points = points
        self.mode = mode
        self.destination = destination
        distanceMeters = LocationGeometry.distanceMeters(forCoordinates: points)
    }

    /// Metres left to travel after `distance` metres from the start, never negative.
    public func remaining(after distance: Double) -> Double {
        max(0, distanceMeters - max(0, distance))
    }
}

extension LocationGeometry {
    static func distanceMeters(forCoordinates points: [LocationCoordinates]) -> Double {
        zip(points, points.dropFirst()).reduce(into: 0.0) { result, pair in
            result += distanceMeters(from: pair.0, to: pair.1)
        }
    }

    /// The point `distanceMeters` along `points` (clamped to the ends) and the segment it is on.
    static func position(
        alongCoordinates points: [LocationCoordinates],
        distanceMeters distance: Double
    ) throws -> (coordinates: LocationCoordinates, segmentIndex: Int) {
        guard let first = points.first else {
            throw LocationPlacesError.invalidValue(field: "points", reason: "must not be empty")
        }
        guard points.count > 1, distance > 0 else {
            return (first, 0)
        }
        var remaining = distance
        for index in 1 ..< points.count {
            let start = points[index - 1]
            let end = points[index]
            let segmentDistance = distanceMeters(from: start, to: end)
            if remaining <= segmentDistance {
                let fraction = segmentDistance == 0 ? 0 : remaining / segmentDistance
                return (
                    try LocationCoordinates(
                        latitude: start.latitude + (end.latitude - start.latitude) * fraction,
                        longitude: start.longitude + (end.longitude - start.longitude) * fraction
                    ),
                    index - 1
                )
            }
            remaining -= segmentDistance
        }
        return (points[points.count - 1], points.count - 2)
    }
}
