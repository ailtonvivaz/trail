import TrailRuntime

/// An accessibility provider that can tell when the device's accessibility settings may have
/// changed outside Trail, so an observer re-reads on a platform signal instead of on a blind timer.
///
/// Optional: a provider without it is observed on the safety interval alone. A signal carries no
/// value, only "read again"; it may fire for changes that are not a setting (the reader drops an
/// equal reading), but it must not miss one the read would see. The signal watches host state
/// and needs no Session.
public protocol AccessibilitySettingsChangeObserving: AccessibilityToolProvider {
    /// Signals until the stream is dropped or its consumer is cancelled, which releases whatever
    /// the provider holds for it. A signal must not cost a device round trip.
    func accessibilitySettingsChanges(deviceID: DeviceID) async throws -> AsyncStream<Void>
}

public extension TrailToolbox {
    /// Opens the provider's accessibility settings change signal. A provider without one answers
    /// `capability_unavailable`: the observer then re-reads on its safety interval only.
    func accessibilitySettingsChanges(for deviceID: DeviceID) async throws -> AsyncStream<Void> {
        guard let provider = provider(namespace: deviceID.namespace) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "No Tool provider is available for this device namespace.",
                details: [.init(key: "namespace", value: deviceID.namespace.rawValue)]
            )
        }
        guard let observing = provider as? any AccessibilitySettingsChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal accessibility settings changes.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.accessibility.rawValue),
                    .init(key: "operation", value: "observe"),
                ]
            )
        }
        return try await observing.accessibilitySettingsChanges(deviceID: deviceID)
    }
}
