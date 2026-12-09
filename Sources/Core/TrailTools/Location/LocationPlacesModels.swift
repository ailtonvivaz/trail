import Foundation
import TrailRuntime

public enum LocationPlacesLimits {
    public static let maximumPlaces = 500
    public static let maximumNameBytes = 256
    public static let maximumStoreBytes = 16 * 1_024 * 1_024
    /// A trip's road path after simplification.
    public static let maximumPointsPerTripPath = 5_000
    /// Unpinned places kept as recents; pinned ones are never pruned.
    public static let maximumUnpinnedRecents = 30
}

public enum LocationTravelMode: String, Codable, CaseIterable, Hashable, Sendable {
    case walk
    case run
    case bike
    case car

    public var defaultSpeedMetersPerSecond: Double {
        switch self {
        case .walk: 1.4
        case .run: 2.9
        case .bike: 5.6
        case .car: 16.7
        }
    }
}

public enum LocationPlacesError: Error, Hashable, Sendable, CustomStringConvertible {
    case invalidValue(field: String, reason: String)
    case limitExceeded(resource: String, maximum: Int)
    case corruptStore
    case storageFailure(operation: String, description: String)

    public var description: String {
        switch self {
        case let .invalidValue(field, reason):
            "Invalid \(field): \(reason)"
        case let .limitExceeded(resource, maximum):
            "The \(resource) limit of \(maximum) was exceeded."
        case .corruptStore:
            "The saved places file is invalid or corrupt."
        case let .storageFailure(operation, description):
            "Location places \(operation) failed: \(description)"
        }
    }
}

public struct SavedLocationPlace: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let detail: String?
    public let coordinates: LocationCoordinates
    public let placeID: String?
    public let pinned: Bool
    public let lastUsedAt: Date
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil,
        pinned: Bool = false,
        lastUsedAt: Date = Date(),
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) throws {
        self.id = id
        self.name = try LocationPlacesContract.validatedName(name)
        self.detail = try LocationPlacesContract.validatedDetail(detail)
        try LocationPlacesContract.validate(coordinates)
        self.placeID = try LocationPlacesContract.validatedPlaceID(placeID)
        try LocationPlacesContract.validateDates(createdAt: createdAt, updatedAt: updatedAt)
        self.coordinates = coordinates
        self.pinned = pinned
        self.lastUsedAt = lastUsedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                id: container.decode(UUID.self, forKey: .id),
                name: container.decode(String.self, forKey: .name),
                detail: container.decodeIfPresent(String.self, forKey: .detail),
                coordinates: container.decode(LocationCoordinates.self, forKey: .coordinates),
                placeID: container.decodeIfPresent(String.self, forKey: .placeID),
                pinned: container.decode(Bool.self, forKey: .pinned),
                lastUsedAt: container.decode(Date.self, forKey: .lastUsedAt),
                createdAt: container.decode(Date.self, forKey: .createdAt),
                updatedAt: container.decode(Date.self, forKey: .updatedAt)
            )
        } catch {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid saved location place.", underlyingError: error)
            )
        }
    }

    /// The same place with other fields; validation runs again.
    func replacing(
        name: String? = nil,
        detail: String?? = nil,
        coordinates: LocationCoordinates? = nil,
        placeID: String?? = nil,
        pinned: Bool? = nil,
        lastUsedAt: Date? = nil,
        updatedAt: Date
    ) throws -> SavedLocationPlace {
        try SavedLocationPlace(
            id: id,
            name: name ?? self.name,
            detail: detail ?? self.detail,
            coordinates: coordinates ?? self.coordinates,
            placeID: placeID ?? self.placeID,
            pinned: pinned ?? self.pinned,
            lastUsedAt: lastUsedAt ?? self.lastUsedAt,
            createdAt: createdAt,
            updatedAt: max(updatedAt, createdAt)
        )
    }

    public var asPlace: LocationPlace {
        get throws {
            try LocationPlace(name: name, detail: detail, coordinates: coordinates, placeID: placeID)
        }
    }
}

public struct LocationPlacesSnapshot: Codable, Hashable, Sendable {
    /// Same-place radius for `remembering` when the resolver gave no id.
    static let samePlaceRadiusMeters = 25.0

    public let places: [SavedLocationPlace]

    /// Pinned first, then most recently used; ties break on creation date then id so every client
    /// and the CLI list the same order.
    public var recents: [SavedLocationPlace] {
        places.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Records a use of `place`: updates the matching saved place (same `placeID`, else within 25 m
    /// with the same name; keeps id, pin and creation date) or adds one, then prunes the unpinned
    /// recents beyond `maximumUnpinnedRecents`.
    public func remembering(_ place: LocationPlace, at date: Date) throws -> LocationPlacesSnapshot {
        var updated = places
        if let index = matchingIndex(for: place) {
            updated[index] = try updated[index].replacing(
                name: place.name,
                detail: .some(place.detail),
                coordinates: place.coordinates,
                placeID: place.placeID.map { Optional($0) },
                lastUsedAt: date,
                updatedAt: date
            )
        } else {
            updated.append(
                try SavedLocationPlace(
                    name: place.name,
                    detail: place.detail,
                    coordinates: place.coordinates,
                    placeID: place.placeID,
                    lastUsedAt: date,
                    createdAt: date,
                    updatedAt: date
                )
            )
        }
        return try LocationPlacesSnapshot(places: updated).pruningRecents()
    }

    /// Drops the oldest unpinned places beyond `maximumUnpinnedRecents`; pinned are never dropped.
    public func pruningRecents() throws -> LocationPlacesSnapshot {
        let unpinned = recents.filter { !$0.pinned }
        guard unpinned.count > LocationPlacesLimits.maximumUnpinnedRecents else { return self }
        let dropped = Set(unpinned.dropFirst(LocationPlacesLimits.maximumUnpinnedRecents).map(\.id))
        return try LocationPlacesSnapshot(places: places.filter { !dropped.contains($0.id) })
    }

    private func matchingIndex(for place: LocationPlace) -> Int? {
        if let placeID = place.placeID, let index = places.firstIndex(where: { $0.placeID == placeID }) {
            return index
        }
        return places.firstIndex { saved in
            saved.name == place.name
                && LocationGeometry.distanceMeters(from: saved.coordinates, to: place.coordinates)
                <= Self.samePlaceRadiusMeters
        }
    }

    public init(places: [SavedLocationPlace] = []) throws {
        try LocationPlacesContract.validate(places: places)
        self.places = places
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(places: container.decode([SavedLocationPlace].self, forKey: .places))
        } catch {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid location places.", underlyingError: error)
            )
        }
    }
}

enum LocationPlacesContract {
    static func validatedName(_ value: String) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              normalized.lengthOfBytes(using: .utf8) <= LocationPlacesLimits.maximumNameBytes
        else {
            throw LocationPlacesError.invalidValue(
                field: "name",
                reason: "must contain between 1 and \(LocationPlacesLimits.maximumNameBytes) UTF-8 bytes"
            )
        }
        return normalized
    }

    static func validatedDetail(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        guard normalized.lengthOfBytes(using: .utf8) <= LocationPlace.maximumDetailBytes else {
            throw LocationPlacesError.invalidValue(
                field: "detail",
                reason: "must contain at most \(LocationPlace.maximumDetailBytes) UTF-8 bytes"
            )
        }
        return normalized
    }

    static func validatedPlaceID(_ value: String?) throws -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard value.lengthOfBytes(using: .utf8) <= LocationPlace.maximumPlaceIDBytes else {
            throw LocationPlacesError.invalidValue(
                field: "placeID",
                reason: "must contain at most \(LocationPlace.maximumPlaceIDBytes) UTF-8 bytes"
            )
        }
        return value
    }

    static func validate(_ coordinates: LocationCoordinates) throws {
        guard coordinates.latitude.isFinite, (-90.0 ... 90.0).contains(coordinates.latitude) else {
            throw LocationPlacesError.invalidValue(field: "latitude", reason: "must be finite and between -90 and 90")
        }
        guard coordinates.longitude.isFinite, (-180.0 ... 180.0).contains(coordinates.longitude) else {
            throw LocationPlacesError.invalidValue(field: "longitude", reason: "must be finite and between -180 and 180")
        }
    }

    static func validateDates(createdAt: Date, updatedAt: Date) throws {
        guard updatedAt >= createdAt else {
            throw LocationPlacesError.invalidValue(field: "updatedAt", reason: "must not precede createdAt")
        }
    }

    static func validate(places: [SavedLocationPlace]) throws {
        guard places.count <= LocationPlacesLimits.maximumPlaces else {
            throw LocationPlacesError.limitExceeded(resource: "saved places", maximum: LocationPlacesLimits.maximumPlaces)
        }
        guard Set(places.map(\.id)).count == places.count else {
            throw LocationPlacesError.invalidValue(field: "places", reason: "contains duplicate identifiers")
        }
        for place in places {
            _ = try SavedLocationPlace(
                id: place.id,
                name: place.name,
                detail: place.detail,
                coordinates: place.coordinates,
                placeID: place.placeID,
                pinned: place.pinned,
                lastUsedAt: place.lastUsedAt,
                createdAt: place.createdAt,
                updatedAt: place.updatedAt
            )
        }
    }
}

public enum LocationGeometry {
    private static let earthRadiusMeters = 6_371_008.8

    public static func distanceMeters(from start: LocationCoordinates, to end: LocationCoordinates) -> Double {
        let startLatitude = start.latitude * .pi / 180
        let endLatitude = end.latitude * .pi / 180
        let latitudeDelta = (end.latitude - start.latitude) * .pi / 180
        let longitudeDelta = (end.longitude - start.longitude) * .pi / 180
        let haversine = sin(latitudeDelta / 2) * sin(latitudeDelta / 2)
            + cos(startLatitude) * cos(endLatitude)
            * sin(longitudeDelta / 2) * sin(longitudeDelta / 2)
        return earthRadiusMeters * 2 * atan2(sqrt(haversine), sqrt(max(0, 1 - haversine)))
    }
}
