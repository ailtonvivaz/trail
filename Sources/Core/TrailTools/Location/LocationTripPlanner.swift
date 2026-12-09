import Foundation
import TrailLogging

private let plannerLogger = TrailLogger(.tools, "location")

public enum LocationTripDestination: Hashable, Sendable {
    /// From the app: a resolved item or a map point.
    case place(LocationPlace)
    case coordinates(LocationCoordinates)
    case placeID(String)
    /// CLI/MCP free text: the first search hit near the origin.
    case query(String)
}

/// The product rule of a trip: mode to transport, destination resolution, simplification, limits.
public struct LocationTripPlanner: Sendable {
    private let geo: any LocationGeoService

    public init(geo: any LocationGeoService) {
        self.geo = geo
    }

    /// Car drives; walk, run and bike use walking paths (cycling has no coverage in many cities).
    public static func transport(for mode: LocationTravelMode) -> LocationRoadTransport {
        switch mode {
        case .car: .driving
        case .walk, .run, .bike: .walking
        }
    }

    /// The path to follow, or a `LocationGeoError` (`noRoute` when the road has fewer than two points).
    public func plan(
        from origin: LocationCoordinates,
        to destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws -> LocationTripPath {
        let place = try await resolve(destination, near: origin)
        try Task.checkCancellation()
        let road = try await geo.roadPath(
            from: origin,
            to: place,
            transport: Self.transport(for: mode)
        )
        guard road.points.count >= 2 else {
            throw LocationGeoError.noRoute
        }
        let points = LocationPathSimplifier.simplified(road.points)
        guard points.count >= 2 else {
            throw LocationGeoError.noRoute
        }
        return try LocationTripPath(points: points, mode: mode, destination: place)
    }

    /// Order: a place with an id is re-resolved (a raw coordinate can be unreachable while the
    /// resolver's item is traced); coordinates; id; free text.
    private func resolve(_ destination: LocationTripDestination, near origin: LocationCoordinates) async throws -> LocationPlace {
        switch destination {
        case let .place(place):
            if let placeID = place.placeID {
                return try await geo.resolve(placeID: placeID)
            }
            return place
        case let .coordinates(coordinates):
            return try await describedOrBare(coordinates)
        case let .placeID(placeID):
            return try await geo.resolve(placeID: placeID)
        case let .query(text):
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw LocationGeoError.placeNotFound }
            guard let first = try await geo.searchPlaces(query, near: origin, limit: 1).first else {
                throw LocationGeoError.placeNotFound
            }
            return first
        }
    }

    /// A map point has no name: ask the resolver, and fall back to the coordinates as data (the
    /// daemon stores no localized text) when it cannot answer.
    private func describedOrBare(_ coordinates: LocationCoordinates) async throws -> LocationPlace {
        do {
            if let described = try await geo.describe(coordinates) {
                return described
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plannerLogger.debug(
                "Could not describe the destination; using its coordinates cause=\(error: error)"
            )
        }
        return try LocationPlace(
            name: String(format: "%.5f, %.5f", coordinates.latitude, coordinates.longitude),
            coordinates: coordinates
        )
    }
}
