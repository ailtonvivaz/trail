import Foundation
import TrailRuntime

extension ObservationTopicRegistry {
    /// The foldable posture topic.
    static func foldTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [
            foldTopic(
                signals: { deviceID in
                    try await application.observeFoldChanges(
                        deviceID: deviceID,
                        owner: try Self.foldObserverOwner(operation: "device.fold.observe-changes")
                    )
                },
                recoveries: { application.deviceAvailabilityChanges() },
                read: { deviceID in
                    let observation = try await application.getDeviceFold(
                        deviceID: deviceID,
                        owner: try Self.foldObserverOwner(operation: "device.fold.observe")
                    )
                    return try DaemonWireMapper.deviceFold(
                        observation,
                        correlationID: "observation",
                        protocolVersion: .current
                    )
                }
            ),
        ]
    }

    static let foldTopicName = "fold"

    /// How long the `fold` topic goes without re-reading when no signal comes: 30 s everywhere, a
    /// net for a source that is down. iOS Simulator: the CoreDevice streams the controller already
    /// consumes push every hinge reading, display report and orientation change. Android Emulator:
    /// the posture notification (gRPC `streamNotification`), the Runner's hinge sensor push (an
    /// angle inside one posture) and its screen change push (a turn from the Emulator's window),
    /// see `AndroidEmulatorSessionConnection.foldChanges`. Physical devices: Trail has no fold
    /// channel on real hardware, so the read answers `unavailable` and only a device
    /// that changes identity would change it.
    static func foldSafetyInterval(for _: DeviceNamespace) -> Duration {
        .seconds(30)
    }

    /// The least time between two signal-driven fold reads: the Android screen change push fires
    /// on every redraw, and one read per 300 ms is enough to follow a turn.
    static let foldMinimumReadSpacing: Duration = .milliseconds(300)

    /// `fold` (device, state): the same finite read as `GET /v0/device-folds`, read at start,
    /// again when the device's fold connection signals a possible change (see
    /// `DeviceFoldChangeObserving`) and on the platform's safety interval. A device that is not
    /// foldable (or is off) is an `unavailable` reading. The daemon's observer owns every lease:
    /// one finite lease per read, and one for the signal while the topic is observed. A signal
    /// that ends (the device restarted, the Session retired) is opened again with a backoff, on
    /// a new lease, so the topic does not fall back to the safety interval for good.
    /// `signals` and `read` are injectable so the topic is testable without a device.
    static func foldTopic<Value: Codable & Hashable & Sendable>(
        safetyInterval: @escaping @Sendable (DeviceID) -> Duration = {
            ObservationTopicRegistry.foldSafetyInterval(for: $0.namespace)
        },
        debounce: Duration = .milliseconds(150),
        signalRetry: SignaledObservationRetry = .init(),
        signals: @escaping @Sendable (DeviceID) async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        read: @escaping @Sendable (DeviceID) async throws -> Value
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: Self.foldTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The fold topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            return try await Self.signaledDeviceTopic(
                name: Self.foldTopicName,
                safetyInterval: safetyInterval(deviceID),
                debounce: debounce,
                minimumReadSpacing: foldMinimumReadSpacing,
                signalRetry: signalRetry,
                signals: { deviceID, _ in try await signals(deviceID) },
                recoveries: recoveries,
                read: { deviceID, _ in try await read(deviceID) }
            ).makeFeed(key, client)
        }
    }

    private static func foldObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}
