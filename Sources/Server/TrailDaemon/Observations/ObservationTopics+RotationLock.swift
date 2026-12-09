import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let rotationLockTopicName = "rotationLock"

    /// How long a physical Android device's `rotationLock` goes without a read when no change
    /// signal comes: the Runner's settings push is the source, this read only a net.
    static let rotationLockSafetyInterval: Duration = .seconds(30)

    /// `rotationLock` (device, state): the device's own "rotate automatically" setting as
    /// `POST /v0/device-rotation-locks` reads it. Only a physical Android device has one: every
    /// other device answers a constant `unavailable` reading, read once per subscription and
    /// never on a timer. The physical Android device is read again on the Runner's settings push
    /// (the Settings app, a quick setting, another tool, or Trail's own change through the
    /// daemon, which the connection signals too) with a 30 s safety read. While the device is locked
    /// since its boot there is no Runner, so no push: the observer reads every second, the
    /// `android_locked_runner` poll exception, until the Runner is back.
    static func rotationLock(application: DaemonApplication) -> ObservationTopicDescriptor {
        rotationLock(
            signals: { deviceID in
                try await application.observeDeviceRotationLockChanges(
                    deviceID: deviceID,
                    owner: try Self.rotationLockObserverOwner(operation: "device.rotation-lock.observe-changes")
                )
            },
            recoveries: { application.deviceAvailabilityChanges() },
            read: { deviceID in
                let observation = try await application.getDeviceRotationLock(
                    deviceID: deviceID,
                    owner: try Self.rotationLockObserverOwner(operation: "device.rotation-lock.read")
                )
                return try DaemonWireMapper.deviceRotationLock(
                    observation,
                    correlationID: "observation",
                    protocolVersion: .current
                )
            }
        )
    }

    /// `rotationLock(application:)` with the signal, the recoveries and the read injected, so the
    /// topic is testable without a device.
    static func rotationLock(
        signals: @escaping @Sendable (DeviceID) async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void>,
        read: @escaping @Sendable (DeviceID) async throws -> Components.Schemas.DeviceRotationLockResponse
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: rotationLockTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            let hasLock = key.deviceID?.namespace == .androidDevice
            return try await Self.signaledDeviceTopic(
                name: Self.rotationLockTopicName,
                safetyInterval: hasLock ? Self.rotationLockSafetyInterval : nil,
                unsignaledInterval: hasLock ? ObservationPollExceptions.androidLockedRunner.interval : nil,
                pollException: hasLock ? ObservationPollExceptions.androidLockedRunner : nil,
                // A device with no lock has no source to open: an open stream that never signals,
                // not a failing source reopened on a backoff.
                signals: { deviceID, _ in hasLock ? try await signals(deviceID) : AsyncStream<Void> { _ in } },
                recoveries: recoveries,
                read: { deviceID, _ in try await read(deviceID) }
            ).makeFeed(key, client)
        }
    }

    private static func rotationLockObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}
