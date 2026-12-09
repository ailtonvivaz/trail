public protocol PerceptionOutputConnection: DeviceSessionConnection {
    /// Which tree a capture reads. A `.foregroundSurface` capture reads whatever app is in front,
    /// so the Runtime checks the application context before trusting it as `applicationID`'s.
    var perceptionScope: PerceptionScope { get }

    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation
}

public extension PerceptionOutputConnection {
    var perceptionScope: PerceptionScope { .application }
}

public enum PerceptionScope: Sendable, Hashable {
    /// The capture reads the requested application's own tree and fails if it is not in front.
    case application
    /// The capture reads the frontmost application's tree (iOS host accessibility tree).
    case foregroundSurface
}
