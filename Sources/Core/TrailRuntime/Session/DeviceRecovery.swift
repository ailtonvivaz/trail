/// Recovery an adapter can demand when it proves a started device unusable in a way that only a
/// lifecycle restart heals (an iOS Simulator booted without its display, for instance).
///
/// The adapter stays the only judge of device health; the coordinator only reads this contract,
/// so CLI, MCP and the desktop heal the same way through `RuntimeCoordinator.openSession`.
public enum DeviceRecovery {
    static let detailKey = "recovery"
    static let restartValue = "restart_device"

    /// A retryable `deviceNotReady` that asks the coordinator to restart the device once.
    public static func restartRequired(
        message: String,
        deviceID: DeviceID,
        cause: String
    ) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: message,
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "cause", value: cause),
                .init(key: detailKey, value: restartValue),
            ]
        )
    }

    public static func requiresRestart(_ error: any Error) -> Bool {
        guard let error = error as? TrailError, error.code == .deviceNotReady else { return false }
        return error.details.contains { $0.key == detailKey && $0.value == restartValue }
    }
}
