import TrailRuntime

public struct LocationCoordinates: Codable, Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) throws {
        guard latitude.isFinite, (-90.0 ... 90.0).contains(latitude) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Latitude must be finite and between -90 and 90 degrees.",
                details: [.init(key: "field", value: "latitude")]
            )
        }
        guard longitude.isFinite, (-180.0 ... 180.0).contains(longitude) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Longitude must be finite and between -180 and 180 degrees.",
                details: [.init(key: "field", value: "longitude")]
            )
        }
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum LocationMutation: String, Codable, Hashable, Sendable {
    case set
    case clear
}

public enum LocationAppliedProvenance: String, Codable, Hashable, Sendable {
    case direct
    case trip
}

public enum LocationAppliedState: Codable, Hashable, Sendable {
    case set(
        coordinates: LocationCoordinates,
        provenance: LocationAppliedProvenance,
        revision: UInt64,
        place: LocationPlace? = nil
    )
    case cleared(provenance: LocationAppliedProvenance, revision: UInt64)

    public var provenance: LocationAppliedProvenance {
        switch self {
        case let .set(_, provenance, _, _), let .cleared(provenance, _):
            provenance
        }
    }

    public var revision: UInt64 {
        switch self {
        case let .set(_, _, revision, _), let .cleared(_, revision):
            revision
        }
    }

    public var coordinates: LocationCoordinates? {
        switch self {
        case let .set(coordinates, _, _, _):
            coordinates
        case .cleared:
            nil
        }
    }

    /// The place the state is titled with: set by a teleport to a place and by arrival at a trip's
    /// destination; `nil` for a bare point, a trip step, a stop or a cleared state.
    public var place: LocationPlace? {
        switch self {
        case let .set(_, _, _, place):
            place
        case .cleared:
            nil
        }
    }
}

public struct LocationMutationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let mutation: LocationMutation
    public let coordinates: LocationCoordinates?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        mutation: LocationMutation,
        coordinates: LocationCoordinates?
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.mutation = mutation
        self.coordinates = coordinates
    }
}

public struct LocationReadbackResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let state: LocationAppliedState

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        state: LocationAppliedState
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
    }
}

extension LocationCoordinates {
    /// Equal within about a centimetre: a device stores the fix as a double of its own.
    func isSamePlace(as other: LocationCoordinates) -> Bool {
        abs(latitude - other.latitude) < 1e-7 && abs(longitude - other.longitude) < 1e-7
    }
}
