/// A Session connection that restarts its device without ending the Session: the generation,
/// its long leases (the screen stream among them) and the platform's host-side channels live
/// through the reboot, so the mirror shows the boot. While the device boots, what needs the guest
/// answers `device_not_ready` (`reason=device_restarting`); the Session's own health checks hold.
///
/// A platform whose restart ends what the Session holds does not conform: the Runtime retires the
/// Session first and restarts the device cold.
public protocol DeviceRestartInSessionConnection: DeviceSessionConnection {
    /// Reboots the device and returns once the new boot is ready, with the Session still alive.
    /// A failure leaves the Session to fail its next ping if it can no longer serve.
    func restartInSession() async throws -> DeviceRestartResult
}

public extension TrailError {
    /// The `reason` detail of an operation refused while the device reboots inside its Session.
    static let deviceRestartingReason = "device_restarting"

    /// An operation that needs the guest, refused while the device reboots inside its Session.
    static func deviceRestarting(capability: String) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device is restarting; this works again once it has booted.",
            retryable: true,
            details: [
                .init(key: "reason", value: deviceRestartingReason),
                .init(key: "capability", value: capability),
            ]
        )
    }
}
