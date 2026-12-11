import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import TrailLogging
import TrailRuntime

private enum OpenStreetMapLog {
    static let geo = TrailLogger(.tools, "location-osm")
}

/// `LocationGeoService` over OpenStreetMap's public services, where MapKit is absent (Linux):
/// Nominatim for place search, address lookup and ids, OSRM (FOSSGIS's
/// routing.openstreetmap.de, car and foot profiles) for roads. Their usage policies allow light
/// personal use: at most one Nominatim request a second (kept here, per process), an identifying
/// User-Agent, no bulk work. A search sends its text to that service, as MapKit sends it to Apple.
/// Place ids are `osm:<N|W|R><id>`, Nominatim's own lookup key.
public struct OpenStreetMapLocationGeoService: LocationGeoService {
    public static let defaultNominatim = URL(string: "https://nominatim.openstreetmap.org")!
    public static let defaultRouting = URL(string: "https://routing.openstreetmap.de")!

    private static let timeout: TimeInterval = 10
    private static let gate = RequestGate(interval: .seconds(1))

    private let nominatim: URL
    private let routing: URL
    private let userAgent: String
    private let session: URLSession

    public init(
        nominatim: URL = Self.defaultNominatim,
        routing: URL = Self.defaultRouting,
        userAgent: String
    ) {
        self.nominatim = nominatim
        self.routing = routing
        self.userAgent = userAgent
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        session = URLSession(configuration: configuration)
    }

    public func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        var items = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "format", value: "jsonv2"),
            URLQueryItem(name: "limit", value: String(min(limit, 40))),
        ]
        if let near {
            // About 50 km around the point, as MapKit's region: a preference, not a filter.
            let delta = 0.45
            items.append(URLQueryItem(
                name: "viewbox",
                value: "\(near.longitude - delta),\(near.latitude + delta),\(near.longitude + delta),\(near.latitude - delta)"
            ))
        }
        let results: [NominatimPlace] = try await nominatimRequest("search", items, operation: "search")
        return results.prefix(limit).compactMap(Self.place)
    }

    public func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? {
        let items = [
            URLQueryItem(name: "lat", value: String(coordinates.latitude)),
            URLQueryItem(name: "lon", value: String(coordinates.longitude)),
            URLQueryItem(name: "format", value: "jsonv2"),
        ]
        let result: NominatimPlace? = try await nominatimRequest("reverse", items, operation: "describe")
        guard let result, result.lat != nil else { return nil }
        // The point asked about, not the address's own center.
        return try? LocationPlace(
            name: Self.name(of: result) ?? Self.coordinateName(coordinates),
            detail: Self.detail(of: result),
            coordinates: coordinates
        )
    }

    public func resolve(placeID: String) async throws -> LocationPlace {
        guard placeID.hasPrefix("osm:"), placeID.count > 5 else { throw LocationGeoError.placeNotFound }
        let items = [
            URLQueryItem(name: "osm_ids", value: String(placeID.dropFirst(4))),
            URLQueryItem(name: "format", value: "jsonv2"),
        ]
        let results: [NominatimPlace] = try await nominatimRequest("lookup", items, operation: "resolve")
        guard let place = results.first.flatMap(Self.place) else { throw LocationGeoError.placeNotFound }
        return place
    }

    public func roadPath(
        from origin: LocationCoordinates,
        to destination: LocationPlace,
        transport: LocationRoadTransport
    ) async throws -> LocationRoadPath {
        let profile = transport == .driving ? "routed-car" : "routed-foot"
        let points = "\(origin.longitude),\(origin.latitude);\(destination.coordinates.longitude),\(destination.coordinates.latitude)"
        var components = URLComponents(
            url: routing.appendingPathComponent("\(profile)/route/v1/driving/\(points)"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "geometries", value: "geojson"),
        ]
        guard let url = components?.url else { throw LocationGeoError.unavailable(reason: "invalid routing URL") }
        // OSRM answers 400 with a JSON `code` (NoRoute, NoSegment) when there is no road.
        let answer: OSRMAnswer = try await request(url, operation: "directions", acceptsClientError: true)
        guard answer.code == "Ok", let route = answer.routes?.first else {
            if answer.code == "NoRoute" || answer.code == "NoSegment" { throw LocationGeoError.noRoute }
            throw LocationGeoError.unavailable(reason: "routing answered \(answer.code)")
        }
        let path = route.geometry.coordinates.compactMap { pair -> LocationCoordinates? in
            guard pair.count >= 2 else { return nil }
            return try? LocationCoordinates(latitude: pair[1], longitude: pair[0])
        }
        guard path.count >= 2 else { throw LocationGeoError.noRoute }
        return LocationRoadPath(points: path, distanceMeters: route.distance, transport: transport)
    }

    // MARK: - Requests

    private func nominatimRequest<Value: Decodable>(
        _ endpoint: String,
        _ items: [URLQueryItem],
        operation: StaticString
    ) async throws -> Value {
        var components = URLComponents(url: nominatim.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)
        components?.queryItems = items
        guard let url = components?.url else { throw LocationGeoError.unavailable(reason: "invalid search URL") }
        await Self.gate.wait()
        return try await request(url, operation: operation)
    }

    private func request<Value: Decodable>(
        _ url: URL,
        operation: StaticString,
        acceptsClientError: Bool = false
    ) async throws -> Value {
        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            OpenStreetMapLog.geo.debug("OpenStreetMap request failed", ["operation": .private("\(operation)"), "error": .error(error)])
            throw LocationGeoError.unavailable(reason: "the map service could not be reached")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw LocationGeoError.throttled }
        guard (200 ..< 300).contains(status) || (acceptsClientError && status == 400) else {
            throw LocationGeoError.unavailable(reason: "the map service answered HTTP \(status)")
        }
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            OpenStreetMapLog.geo.debug("OpenStreetMap answer unreadable", ["operation": .private("\(operation)"), "error": .error(error)])
            throw LocationGeoError.unavailable(reason: "the map service answered something Trail cannot read")
        }
    }

    // MARK: - Conversion

    private struct NominatimPlace: Decodable {
        let osmType: String?
        let osmID: Int?
        let lat: String?
        let lon: String?
        let name: String?
        let displayName: String?

        enum CodingKeys: String, CodingKey {
            case osmType = "osm_type"
            case osmID = "osm_id"
            case lat, lon, name
            case displayName = "display_name"
        }
    }

    private struct OSRMAnswer: Decodable {
        struct Route: Decodable {
            struct Geometry: Decodable { let coordinates: [[Double]] }
            let distance: Double
            let geometry: Geometry
        }

        let code: String
        let routes: [Route]?
    }

    private static func place(_ item: NominatimPlace) -> LocationPlace? {
        guard let lat = item.lat.flatMap(Double.init), let lon = item.lon.flatMap(Double.init),
              let coordinates = try? LocationCoordinates(latitude: lat, longitude: lon)
        else {
            OpenStreetMapLog.geo.debug("Dropped a place with invalid coordinates")
            return nil
        }
        let placeID: String? = switch (item.osmType, item.osmID) {
        case let ("node", id?): "osm:N\(id)"
        case let ("way", id?): "osm:W\(id)"
        case let ("relation", id?): "osm:R\(id)"
        default: nil
        }
        do {
            return try LocationPlace(
                name: name(of: item) ?? coordinateName(coordinates),
                detail: detail(of: item),
                coordinates: coordinates,
                placeID: placeID
            )
        } catch {
            OpenStreetMapLog.geo.debug("Dropped a place the place contract rejected", ["error": .error(error)])
            return nil
        }
    }

    private static func name(of item: NominatimPlace) -> String? {
        let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        return item.displayName?.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The address without the name, at most 80 characters (as the MapKit service writes it).
    private static func detail(of item: NominatimPlace) -> String? {
        guard let display = item.displayName else { return nil }
        var parts = display.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if let name = name(of: item), parts.first == name { parts.removeFirst() }
        let line = parts.joined(separator: ", ")
        return line.isEmpty ? nil : String(line.prefix(80))
    }

    private static func coordinateName(_ value: LocationCoordinates) -> String {
        String(format: "%.5f, %.5f", value.latitude, value.longitude)
    }
}

/// At most one request per `interval` across the process: Nominatim's usage policy.
private actor RequestGate {
    private let interval: Duration
    private var next: ContinuousClock.Instant?

    init(interval: Duration) {
        self.interval = interval
    }

    func wait() async {
        let now = ContinuousClock.now
        let start = max(now, next ?? now)
        next = start + interval
        guard start > now else { return }
        do {
            try await Task.sleep(until: start, clock: .continuous)
        } catch {
            OpenStreetMapLog.geo.debug("Map request pacing cancelled", ["error": .error(error)])
        }
    }
}
