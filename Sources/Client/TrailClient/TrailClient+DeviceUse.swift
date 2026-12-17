import Foundation

/// Using a physical device on demand and the daemon-wide physical device settings.
/// Host-level: none of these takes a Session lease of the caller; the daemon holds the device.
public extension TrailClient {
    /// The daemon-wide settings of physical devices.
    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences {
        try await withEnsuredHostWire { wire in
            try await wire.physicalDevicePreferences()
        }
    }

    /// Changes the settings and returns them as they are now.
    func setPhysicalDevicePreferences(
        _ preferences: PhysicalDevicePreferences
    ) async throws -> PhysicalDevicePreferences {
        try await withEnsuredHostWire { wire in
            try await wire.setPhysicalDevicePreferences(preferences)
        }
    }

    /// The settings now, then every change, until the caller stops iterating. Connection drops
    /// are handled by `observe(_:)`; a `stale` or `current` mark carries no new value and is skipped.
    func observePhysicalDevicePreferences() -> AsyncThrowingStream<PhysicalDevicePreferences, any Error> {
        let source = observe(TrailObservationTopic<PhysicalDevicePreferences>.physicalDevicePreferences)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in source {
                        if let value = element.value { continuation.yield(value) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension TrailClientWire {
    func useDevice(deviceID _: String) async throws -> DeviceUseReceipt {
        throw TrailClientError(code: .internal, message: "No device use operation was configured.")
    }

    func releaseDevice(deviceID _: String) async throws -> DeviceUseReleaseReceipt {
        throw TrailClientError(code: .internal, message: "No device use release operation was configured.")
    }

    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences {
        throw TrailClientError(code: .internal, message: "No physical device preferences operation was configured.")
    }

    func setPhysicalDevicePreferences(
        _: PhysicalDevicePreferences
    ) async throws -> PhysicalDevicePreferences {
        throw TrailClientError(code: .internal, message: "No physical device preferences operation was configured.")
    }
}

public extension DeviceUseReceipt {
    /// The error a caller reports when the use settled as `failed`: the daemon's `failureCode`
    /// (else `device_not_ready`) and its `failureReason` when it named one, not retryable by
    /// repeating the call. `nil` for any other state.
    var failure: TrailClientError? {
        guard usage.state == .failed else { return nil }
        let code = usage.failureCode.flatMap(TrailClientErrorCode.init(rawValue:)) ?? .deviceNotReady
        return TrailClientError(
            code: code,
            message: "Trail could not open the device; it keeps the request until it is released.",
            retryable: false,
            correlationID: metadata.correlationID,
            details: [
                .init(key: "deviceId", value: deviceID),
                .init(key: "reason", value: "use_failed"),
            ] + (usage.failureReason.map { [.init(key: "failureReason", value: $0)] } ?? [])
        )
    }
}
