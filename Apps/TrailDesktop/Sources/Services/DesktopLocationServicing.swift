import Foundation
import TrailClient

/// What one reading of the `location` topic says.
enum DesktopLocationReading: Sendable {
    case applied(LocationReadbackResult)
    /// The device has a session but nothing Trail can read back.
    case unknown
    case failed(any Error)
}

/// The Location tab's calls to the daemon. State comes only from the four `observe…` streams
/// (snapshot on subscribe + each change); the rest are actions and the on-demand search.
protocol DesktopLocationServicing: Sendable {
    func observeLocation(deviceID: String) async -> AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error>
    func observeLocationTrip(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error>
    func observeLocationTripPath(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error>
    func observeLocationPlaces() async -> AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error>

    func searchLocationPlaces(query: String, deviceID: String, limit: Int?) async throws -> [LocationPlace]
    func teleport(deviceID: String, coordinates: LocationCoordinates, place: LocationPlace?) async throws
    func clearLocation(deviceID: String) async throws
    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws
    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws
    func savePlace(_ place: LocationPlace, id: UUID?, pinned: Bool?) async throws
    func setPlacePinned(id: UUID, pinned: Bool) async throws
    func deletePlace(id: UUID) async throws
}

extension TrailDesktopService: DesktopLocationServicing {
    func observeLocation(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<LocationReadbackResult>>.location(
                deviceID: deviceID
            )),
            topic: "location"
        ) { (reading: TrailObservedReading<LocationReadbackResult>) -> DesktopLocationReading in
            switch reading {
            case let .available(result):
                .applied(result)
            case let .unavailable(error):
                // Nothing readable yet is a fact (unknown), not a failure.
                Self.isUnknownLocation(error, deviceID: deviceID) ? .unknown : .failed(error)
            }
        }
    }

    func observeLocationTrip(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<LocationTripStatus>.locationTrip(deviceID: deviceID)),
            topic: "locationTrip"
        ) { $0 }
    }

    func observeLocationTripPath(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<LocationTripPath>.locationTripPath(deviceID: deviceID)),
            topic: "locationTripPath"
        ) { $0 }
    }

    func observeLocationPlaces() async -> AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<LocationPlacesSnapshot>.locationPlaces),
            topic: "locationPlaces"
        ) { $0 }
    }

    func searchLocationPlaces(query: String, deviceID: String, limit: Int?) async throws -> [LocationPlace] {
        try await client.searchLocationPlaces(query: query, deviceID: deviceID, limit: limit).places
    }

    func teleport(deviceID: String, coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        _ = try await client.setLocation(
            deviceID: deviceID,
            latitude: coordinates.latitude,
            longitude: coordinates.longitude,
            place: place
        )
    }

    func clearLocation(deviceID: String) async throws {
        _ = try await client.clearLocation(deviceID: deviceID)
    }

    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws {
        _ = try await client.startLocationTrip(deviceID: deviceID, destination: destination, mode: mode)
    }

    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws {
        _ = try await client.controlLocationTrip(deviceID: deviceID, action: action, mode: mode)
    }

    func savePlace(_ place: LocationPlace, id: UUID?, pinned: Bool?) async throws {
        _ = try await client.saveLocationPlace(
            id: id,
            name: place.name,
            detail: place.detail,
            coordinates: place.coordinates,
            placeID: place.placeID,
            pinned: pinned
        )
    }

    func setPlacePinned(id: UUID, pinned: Bool) async throws {
        _ = try await client.setLocationPlacePinned(id: id, pinned: pinned)
    }

    func deletePlace(id: UUID) async throws {
        _ = try await client.deleteLocationPlace(id: id)
    }

    private nonisolated static func isUnknownLocation(_ error: TrailClientError, deviceID: String) -> Bool {
        guard error.code == .capabilityUnavailable else { return false }
        let details = Dictionary(error.details.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        return details["state"] == "unknown" && details["operation"] == "current"
            && details["capability"] == "location" && details["deviceId"] == deviceID
    }
}
