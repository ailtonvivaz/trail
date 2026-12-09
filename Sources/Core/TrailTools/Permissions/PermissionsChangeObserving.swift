import TrailRuntime

/// A provider that can tell when an application's permissions may have changed, so an observer
/// re-reads them on a platform signal instead of on a blind timer.
///
/// Optional: a permissions provider without it is observed on the safety interval alone. A signal
/// carries no value, only "read again"; it may fire for changes that are not this application's
/// (the reader drops equal values), but it must not miss one that the read would see.
public protocol PermissionsChangeObserving: PermissionsToolProvider {
    /// How often an observer re-reads even without a signal (a net for a change the platform
    /// does not signal), sized to what one read costs on the platform.
    var permissionsSafetyInterval: Duration { get }

    /// Signals until the stream is dropped or its consumer is cancelled, which releases whatever
    /// the provider holds for it. The stream is built once per observation; a signal must not
    /// cost a device round trip. It ends by itself when the platform source goes away.
    func permissionChanges(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AsyncStream<Void>
}

public enum PermissionChangeObservation {
    /// The safety interval of a provider that does not observe permission changes.
    public static let defaultSafetyInterval: Duration = .seconds(3)
}

public extension TrailToolbox {
    /// The safety interval of the device's provider, known without a Session.
    func permissionsSafetyInterval(for deviceID: DeviceID) -> Duration {
        (provider(namespace: deviceID.namespace) as? any PermissionsChangeObserving)?
            .permissionsSafetyInterval ?? PermissionChangeObservation.defaultSafetyInterval
    }

    /// Opens the provider's permission change signal for `bundleID`. A provider without one
    /// answers `capability_unavailable`: the observer then re-reads on its safety interval only.
    /// The stream may need the Session behind `access` (the Android signal borrows its lease), so
    /// the caller keeps that lease until it stops consuming the stream.
    func observePermissionChanges(
        bundleID: String,
        using access: DeviceSessionAccess,
    ) async throws -> AsyncStream<Void> {
        try PermissionContract.validate(bundleID: bundleID)
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let observing = provider as? any PermissionsChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal permission changes.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.permissions.rawValue),
                    .init(key: "operation", value: "observe"),
                ],
            )
        }
        return try await observing.permissionChanges(bundleID: bundleID, for: context)
    }
}
