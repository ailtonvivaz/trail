public enum LocationRoadTransport: String, Codable, Sendable {
    case driving
    case walking
}

/// A road as the resolver returned it, before Trail simplifies it.
public struct LocationRoadPath: Hashable, Sendable {
    /// At least 2, as the resolver returned them.
    public let points: [LocationCoordinates]
    public let distanceMeters: Double
    public let transport: LocationRoadTransport

    public init(points: [LocationCoordinates], distanceMeters: Double, transport: LocationRoadTransport) {
        self.points = points
        self.distanceMeters = distanceMeters
        self.transport = transport
    }
}

public enum LocationGeoError: Error, Hashable, Sendable, CustomStringConvertible {
    case noRoute
    case placeNotFound
    case throttled
    case unavailable(reason: String)

    public var description: String {
        switch self {
        case .noRoute: "No road connects the origin to the destination."
        case .placeNotFound: "The place was not found."
        case .throttled: "The map service is throttling requests."
        case let .unavailable(reason): "The map service is unavailable: \(reason)"
        }
    }
}

/// Place search, address lookup and road routing behind one contract, so the CLI, MCP and the app
/// get the same road for the same request. macOS implements it with MapKit; `nil` in the daemon
/// means `capability_unavailable`.
public protocol LocationGeoService: Sendable {
    func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace]
    func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace?
    func resolve(placeID: String) async throws -> LocationPlace
    func roadPath(
        from origin: LocationCoordinates,
        to destination: LocationPlace,
        transport: LocationRoadTransport
    ) async throws -> LocationRoadPath
}
