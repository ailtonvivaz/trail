import TrailRuntime

/// A biometrics provider that can tell when the device's biometric enrollment may have changed
/// outside Trail (enrolled from the device's own Settings, by another tool), so an observer
/// re-reads on a platform signal instead of on a timer.
///
/// Optional: a provider without it is observed on its other signals and the safety interval. A
/// signal carries no value, only "read again". It watches host state and needs no Session.
public protocol BiometricEnrollmentChangeObserving: BiometricsToolProvider {
    /// Signals until the stream is dropped or its consumer is cancelled. A signal must not cost a
    /// device round trip.
    func biometricEnrollmentChanges(deviceID: DeviceID) async throws -> AsyncStream<Void>
}

public extension TrailToolbox {
    /// Opens the provider's biometric enrollment change signal; `capability_unavailable` when the
    /// provider has none.
    func biometricEnrollmentChanges(for deviceID: DeviceID) async throws -> AsyncStream<Void> {
        guard let observing = provider(namespace: deviceID.namespace) as? any BiometricEnrollmentChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal biometric enrollment changes.",
                details: [
                    .init(key: "namespace", value: deviceID.namespace.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.biometrics.rawValue),
                    .init(key: "operation", value: "observe"),
                ]
            )
        }
        return try await observing.biometricEnrollmentChanges(deviceID: deviceID)
    }
}
