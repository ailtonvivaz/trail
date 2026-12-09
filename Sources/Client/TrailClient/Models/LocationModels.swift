public struct LocationCoordinates: Codable, Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) throws {
        try LocationContract.validate(latitude: latitude, longitude: longitude)
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum LocationMutation: String, Codable, Hashable, Sendable {
    case set
    case clear
}

public struct LocationMutationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let mutation: LocationMutation
    public let coordinates: LocationCoordinates?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        mutation: LocationMutation,
        coordinates: LocationCoordinates?,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.mutation = mutation
        self.coordinates = coordinates
        self.metadata = metadata
    }
}

enum LocationContract {
    static func validate(latitude: Double, longitude: Double) throws {
        guard latitude.isFinite, (-90.0 ... 90.0).contains(latitude) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Latitude must be finite and between -90 and 90 degrees.",
                details: [.init(key: "field", value: "latitude")]
            )
        }
        guard longitude.isFinite, (-180.0 ... 180.0).contains(longitude) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Longitude must be finite and between -180 and 180 degrees.",
                details: [.init(key: "field", value: "longitude")]
            )
        }
    }
}
