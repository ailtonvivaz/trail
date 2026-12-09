import Foundation

public enum LocationTravelMode: String, Codable, CaseIterable, Hashable, Sendable {
    case walk
    case run
    case bike
    case car
}

/// A named point on the map: what a search returned, what a trip goes to, what the applied
/// location is titled with. `placeID` is the map resolver's opaque id; a place with one is
/// re-resolved before a trip is traced to it.
public struct LocationPlace: Codable, Hashable, Sendable {
    public let name: String
    /// The address line.
    public let detail: String?
    public let coordinates: LocationCoordinates
    public let placeID: String?

    public init(
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil
    ) {
        self.name = name
        self.detail = detail
        self.coordinates = coordinates
        self.placeID = placeID
    }

    private enum CodingKeys: String, CodingKey {
        case name, detail, coordinates
        case placeID = "placeId"
    }
}

/// Where a trip goes: exactly one way to name the destination.
public enum LocationTripDestination: Hashable, Sendable {
    /// A resolved item or map point from the app.
    case place(LocationPlace)
    /// A raw point.
    case coordinates(LocationCoordinates)
    /// A map resolver id.
    case placeID(String)
    /// Free text: the first hit near the origin wins, and the status's `destination` says which.
    case query(String)
}

/// The places a search found, best first.
public struct LocationSearchResult: Codable, Hashable, Sendable {
    public let places: [LocationPlace]
    public let metadata: ResponseMetadata

    public init(places: [LocationPlace], metadata: ResponseMetadata) {
        self.places = places
        self.metadata = metadata
    }
}

/// A saved place: the recents (pinned first, then by last use, newest first). Unpinned
/// ones are kept up to 30; pinned ones are never pruned.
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
        id: UUID,
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil,
        pinned: Bool = false,
        lastUsedAt: Date? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.coordinates = coordinates
        self.placeID = placeID
        self.pinned = pinned
        self.lastUsedAt = lastUsedAt ?? updatedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The place as a trip destination or a teleport target.
    public var place: LocationPlace {
        LocationPlace(name: name, detail: detail, coordinates: coordinates, placeID: placeID)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, detail, coordinates, pinned, lastUsedAt, createdAt, updatedAt
        case placeID = "placeId"
    }
}

public struct LocationPlacesSnapshot: Codable, Hashable, Sendable {
    public let places: [SavedLocationPlace]
    public let metadata: ResponseMetadata

    public init(
        places: [SavedLocationPlace],
        metadata: ResponseMetadata
    ) {
        self.places = places
        self.metadata = metadata
    }
}

public enum LocationTripPhase: String, Codable, Hashable, Sendable {
    case idle
    case routing
    case playing
    case paused
    case stopped
    case completed
    case failed
}

public enum LocationTripControlAction: String, Codable, Hashable, Sendable, CaseIterable {
    case pause
    case resume
    case configure
    case stop
}

/// Why a trip failed: the daemon's `failureReason`.
public enum LocationTripFailureReason: String, Codable, Hashable, Sendable, CaseIterable {
    case noRoute
    case placeNotFound
    case originUnknown
    case geoUnavailable
    case device
}

/// The device's trip as the daemon reports it. One trip per device; the
/// road itself is on the `locationTripPath` topic under `pathRevision`.
public struct LocationTripStatus: Codable, Hashable, Sendable {
    public let deviceID: String
    public let phase: LocationTripPhase
    public let currentSegmentIndex: Int?
    public let currentCoordinates: LocationCoordinates?
    public let elapsedMilliseconds: UInt64
    public let distanceMeters: Double
    public let pathDistanceMeters: Double
    public let remainingMeters: Double
    public let remainingSeconds: Double?
    public let fractionCompleted: Double
    public let mode: LocationTravelMode?
    public let effectiveSpeedMetersPerSecond: Double?
    public let destination: LocationPlace?
    public let pathRevision: UInt64?
    public let failureReason: LocationTripFailureReason?
    public let failureDescription: String?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        phase: LocationTripPhase,
        currentSegmentIndex: Int? = nil,
        currentCoordinates: LocationCoordinates? = nil,
        elapsedMilliseconds: UInt64,
        distanceMeters: Double,
        pathDistanceMeters: Double,
        remainingMeters: Double,
        remainingSeconds: Double? = nil,
        fractionCompleted: Double,
        mode: LocationTravelMode? = nil,
        effectiveSpeedMetersPerSecond: Double? = nil,
        destination: LocationPlace? = nil,
        pathRevision: UInt64? = nil,
        failureReason: LocationTripFailureReason? = nil,
        failureDescription: String? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.phase = phase
        self.currentSegmentIndex = currentSegmentIndex
        self.currentCoordinates = currentCoordinates
        self.elapsedMilliseconds = elapsedMilliseconds
        self.distanceMeters = distanceMeters
        self.pathDistanceMeters = pathDistanceMeters
        self.remainingMeters = remainingMeters
        self.remainingSeconds = remainingSeconds
        self.fractionCompleted = fractionCompleted
        self.mode = mode
        self.effectiveSpeedMetersPerSecond = effectiveSpeedMetersPerSecond
        self.destination = destination
        self.pathRevision = pathRevision
        self.failureReason = failureReason
        self.failureDescription = failureDescription
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case phase, currentSegmentIndex, currentCoordinates, elapsedMilliseconds
        case distanceMeters, pathDistanceMeters, remainingMeters, remainingSeconds
        case fractionCompleted, mode, effectiveSpeedMetersPerSecond, destination
        case pathRevision, failureReason, failureDescription, metadata
        case deviceID = "deviceId"
    }
}

/// The road of the device's trip, published once per trip on the `locationTripPath` topic
/// (not on every step). `pathRevision` 0 with no points means the device has no trip road.
public struct LocationTripPath: Codable, Hashable, Sendable {
    public let deviceID: String
    public let pathRevision: UInt64
    public let points: [LocationCoordinates]
    public let destination: LocationPlace?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        pathRevision: UInt64,
        points: [LocationCoordinates],
        destination: LocationPlace? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.pathRevision = pathRevision
        self.points = points
        self.destination = destination
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case pathRevision, points, destination, metadata
        case deviceID = "deviceId"
    }
}
