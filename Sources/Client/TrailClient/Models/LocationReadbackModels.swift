public enum LocationAppliedProvenance: String, Codable, Hashable, Sendable, CaseIterable {
    case direct
    case trip = "trip"
}

public enum LocationAppliedState: Codable, Hashable, Sendable {
    case set(
        coordinates: LocationCoordinates,
        provenance: LocationAppliedProvenance,
        revision: UInt64
    )
    case cleared(provenance: LocationAppliedProvenance, revision: UInt64)
}

public struct LocationReadbackResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let state: LocationAppliedState
    /// What titles the position: set by a teleport to a place and by arrival at a trip's
    /// destination; nil for a bare point, a trip step, a stop or a cleared state.
    public let place: LocationPlace?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        state: LocationAppliedState,
        place: LocationPlace? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.place = place
        self.metadata = metadata
    }
}
