public struct LocationTripObservationOpened: Hashable, Sendable {
    public let streamID: String
    public let deviceID: String
    public let snapshot: LocationTripStatus

    public init(
        streamID: String,
        deviceID: String,
        snapshot: LocationTripStatus
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.snapshot = snapshot
    }
}

public struct LocationTripFollow: Sendable {
    public let opened: LocationTripObservationOpened
    public let events: AsyncThrowingStream<LocationTripStatus, any Error>
    private let closeOperation: @Sendable () async throws -> Void

    init(
        opened: LocationTripObservationOpened,
        events: AsyncThrowingStream<LocationTripStatus, any Error>,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.opened = opened
        self.events = events
        closeOperation = close
    }

    public func close() async throws {
        try await closeOperation()
    }
}
