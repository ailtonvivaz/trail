import CoreLocation
import Foundation
import MapKit
import TrailLogging
import TrailTools

private enum MapKitLog {
    static let geo = TrailLogger(.tools, "location-mapkit")
}

/// `LocationGeoService` over MapKit. Works in a process with no UI (the daemon): search and
/// directions work with only the main queue served.
/// MapKit types are non-Sendable and stay inside this file; only core value types leave.
public struct MapKitLocationGeoService: LocationGeoService {
    public static let defaultTimeout: Duration = .seconds(10)

    private let timeout: Duration

    public init(timeout: Duration = MapKitLocationGeoService.defaultTimeout) {
        self.timeout = timeout
    }

    public func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        return try await Self.bounded(timeout, operation: "search") {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = trimmed
            if let near {
                request.region = MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: near.latitude, longitude: near.longitude),
                    latitudinalMeters: 50_000,
                    longitudinalMeters: 50_000
                )
            }
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems.prefix(limit).compactMap { Self.place(from: $0) }
        }
    }

    public func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? {
        try await Self.bounded(timeout, operation: "describe") {
            let location = CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(location)
            guard let placemark = placemarks.first else { return nil }
            let name = Self.firstNonEmpty(placemark.name, placemark.thoroughfare, placemark.locality)
                ?? Self.coordinateName(coordinates)
            return try? LocationPlace(
                name: name,
                detail: Self.address(of: placemark),
                coordinates: coordinates
            )
        }
    }

    public func resolve(placeID: String) async throws -> LocationPlace {
        try await Self.bounded(timeout, operation: "resolve") {
            guard let identifier = MKMapItem.Identifier(rawValue: placeID) else {
                throw LocationGeoError.placeNotFound
            }
            let item = try await MKMapItemRequest(mapItemIdentifier: identifier).mapItem
            guard let place = Self.place(from: item) else { throw LocationGeoError.placeNotFound }
            return place
        }
    }

    public func roadPath(
        from origin: LocationCoordinates,
        to destination: LocationPlace,
        transport: LocationRoadTransport
    ) async throws -> LocationRoadPath {
        try await Self.bounded(timeout, operation: "directions") {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: Self.coordinate(origin)))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: Self.coordinate(destination.coordinates)))
            request.transportType = transport == .driving ? .automobile : .walking
            let response = try await MKDirections(request: request).calculate()
            guard let route = response.routes.first else { throw LocationGeoError.noRoute }
            let polyline = route.polyline
            var raw = [CLLocationCoordinate2D](
                repeating: CLLocationCoordinate2D(),
                count: polyline.pointCount
            )
            polyline.getCoordinates(&raw, range: NSRange(location: 0, length: polyline.pointCount))
            let points = raw.compactMap { try? LocationCoordinates(latitude: $0.latitude, longitude: $0.longitude) }
            guard points.count >= 2 else { throw LocationGeoError.noRoute }
            return LocationRoadPath(points: points, distanceMeters: route.distance, transport: transport)
        }
    }

    // MARK: - Conversion

    private static func coordinate(_ value: LocationCoordinates) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: value.latitude, longitude: value.longitude)
    }

    private static func place(from item: MKMapItem) -> LocationPlace? {
        let coordinate = item.placemark.coordinate
        guard let coordinates = try? LocationCoordinates(latitude: coordinate.latitude, longitude: coordinate.longitude) else {
            MapKitLog.geo.debug("Dropped a map item with invalid coordinates")
            return nil
        }
        let name = firstNonEmpty(item.name, item.placemark.name, item.placemark.thoroughfare)
            ?? coordinateName(coordinates)
        do {
            return try LocationPlace(
                name: name,
                detail: address(of: item.placemark),
                coordinates: coordinates,
                placeID: item.identifier?.rawValue
            )
        } catch {
            MapKitLog.geo.debug("Dropped a map item the place contract rejected", ["error": .error(error)])
            return nil
        }
    }

    private static func address(of placemark: CLPlacemark) -> String? {
        let parts = [
            [placemark.thoroughfare, placemark.subThoroughfare].compactMap { $0 }.joined(separator: ", "),
            placemark.subLocality ?? "",
            placemark.locality ?? "",
            placemark.administrativeArea ?? "",
        ].filter { !$0.isEmpty }
        let line = parts.joined(separator: ", ")
        return line.isEmpty ? nil : String(line.prefix(80))
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    private static func coordinateName(_ value: LocationCoordinates) -> String {
        String(format: "%.5f, %.5f", value.latitude, value.longitude)
    }

    // MARK: - Timeout and error mapping

    /// Runs MapKit work on the main actor (MapKit's home) and gives up after `timeout` even when the call
    /// ignores cancellation: the first of work and timer to finish wins.
    private static func bounded<Value: Sendable>(
        _ timeout: Duration,
        operation: StaticString,
        _ work: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        let race = Race<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                let job = Task { @MainActor in
                    do {
                        race.finish(.success(try await work()))
                    } catch {
                        race.finish(.failure(mapped(error, operation: operation)))
                    }
                }
                let timer = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return // cancelled because the work finished first
                    }
                    MapKitLog.geo.debug("MapKit call timed out", ["operation": .public(operation)])
                    race.finish(.failure(LocationGeoError.unavailable(reason: "MapKit \(operation) timed out.")))
                    job.cancel()
                }
                race.onFinish { timer.cancel() }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    private static func mapped(_ error: any Error, operation: StaticString) -> any Error {
        if error is LocationGeoError || error is CancellationError { return error }
        if let mkError = error as? MKError {
            switch mkError.code {
            case .directionsNotFound: return LocationGeoError.noRoute
            case .placemarkNotFound: return LocationGeoError.placeNotFound
            case .loadingThrottled: return LocationGeoError.throttled
            default: break
            }
        }
        if let clError = error as? CLError {
            switch clError.code {
            case .geocodeFoundNoResult: return LocationGeoError.placeNotFound
            case .network: return LocationGeoError.unavailable(reason: "No network.")
            default: break
            }
        }
        MapKitLog.geo.debug(
            "MapKit call failed",
            ["operation": .public(operation), "error": .error(error)]
        )
        return LocationGeoError.unavailable(reason: error.localizedDescription)
    }
}

/// Resumes its continuation exactly once, from whichever of work, timer or cancellation comes first.
private final class Race<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var finished = false
    private var pendingResult: Result<Value, any Error>?
    private var finishHandler: (@Sendable () -> Void)?

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        if let pendingResult {
            lock.unlock()
            continuation.resume(with: pendingResult)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func onFinish(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            handler()
            return
        }
        finishHandler = handler
        lock.unlock()
    }

    func finish(_ result: Result<Value, any Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        let handler = finishHandler
        finishHandler = nil
        lock.unlock()
        continuation?.resume(with: result)
        handler?()
    }
}
