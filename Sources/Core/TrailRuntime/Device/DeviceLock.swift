/// Whether the device's screen lock keeps the Session from its full capability set.
///
/// A locked device still streams its screen, takes screenshots and accepts touch and keyboard
/// input, so its user (or an agent the user gave the PIN to) can unlock it through Trail. What
/// needs the unlocked user (perception, accessibility, clipboard, app context) fails with
/// `device_not_ready` and the `device_locked` reason until then. Trail never unlocks a device.
public enum DeviceLockState: String, Codable, Sendable, Hashable, CaseIterable {
    /// The lock screen is showing: the device waits for its user to unlock it.
    case locked
    /// The device was unlocked; what it needs unlocked (the Runner) is still starting.
    case unlocking
    /// The device is unlocked and the Session has its full capability set.
    case unlocked
}

/// Platform capability of a Session that can come up while its device is locked.
public protocol DeviceLockConnection: DeviceSessionConnection {
    /// The lock state the Session knows now, without a platform round-trip.
    func deviceLockState() async -> DeviceLockState
}

/// A lock connection that can tell when the device's lock state may have changed (the screen
/// locked or unlocked, the passcode was entered), so an observer re-reads it on a platform
/// signal instead of on a blind timer.
///
/// Optional: a lock connection without it is observed on the observer's interval alone. A signal
/// carries no value, only "read again"; it may fire for a change the read does not show (the
/// reader drops equal values), and should not miss one it can see. It must not cost a device
/// round trip per signal.
public protocol DeviceLockChangeObserving: DeviceLockConnection {
    /// Signals until the stream is dropped or its consumer is cancelled, which releases whatever
    /// the connection holds for it. It ends by itself when the platform source or the Session
    /// goes away.
    func deviceLockChanges() async throws -> AsyncStream<Void>
}

public extension TrailError {
    /// The `reason` detail of an operation refused because the device is locked.
    static let deviceLockedReason = "device_locked"

    /// The operation needs the unlocked device; the lock screen is showing.
    static func deviceLocked(capability: String) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device is locked: its lock screen is showing. Ask the user to unlock it "
                + "(or for the PIN, and enter it with tap and type input), then retry. "
                + "Screenshots, the screen stream and input work while the device is locked.",
            retryable: true,
            details: [
                .init(key: "reason", value: deviceLockedReason),
                .init(key: "capability", value: capability),
            ]
        )
    }

    /// The transport the Session's generation rode on is gone (cable out, Wi‑Fi dropped): the
    /// physical device is no longer connected through it (F1.3, `device_disconnected`). The next
    /// lease opens a new generation on whatever transport remains.
    static func deviceDisconnected(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device was disconnected. Reconnect it (cable or Wi‑Fi), then retry.",
            retryable: true,
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue),
                .init(key: "deviceId", value: deviceID.rawValue),
            ]
        )
    }

    /// Whether the error says the device was disconnected (`deviceDisconnected(deviceID:)`, or an
    /// outcome-unknown action marked by `disconnecting(deviceID:)`).
    var isDeviceDisconnection: Bool {
        details.contains { $0.key == "reason" && $0.value == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue }
    }

    /// This error, failed because the device was disconnected under it. An action whose outcome
    /// is unknown keeps that code and stays non-retryable (it may have reached the device; a blind
    /// retry could run it twice), gaining the `device_disconnected` reason; anything else becomes
    /// `deviceDisconnected(deviceID:)`.
    func disconnecting(deviceID: DeviceID) -> TrailError {
        guard code == .actionOutcomeUnknown else { return .deviceDisconnected(deviceID: deviceID) }
        return TrailError(
            code: .actionOutcomeUnknown,
            message: "The device was disconnected while the action ran; whether it took effect is unknown. Reconnect it and read the screen before repeating the action.",
            retryable: false,
            details: details.filter { $0.key != "reason" && $0.key != "deviceId" } + [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue),
                .init(key: "deviceId", value: deviceID.rawValue),
            ],
            causes: causes
        )
    }

    /// Why a physical device whose generation's transport is gone cannot be used now, from the
    /// adapter's diagnostic: disconnected, or still connected but not usable (no longer trusted,
    /// OS unsupported), which reconnecting does not fix.
    static func physicalDeviceUnavailable(deviceID: DeviceID, diagnostic: SafeDiagnostic?) -> TrailError {
        guard let diagnostic,
              diagnostic.code != PhysicalDeviceDiagnostic.deviceDisconnected.rawValue,
              diagnostic.code != PhysicalDeviceDiagnostic.localNetworkDenied.rawValue
        else {
            return .deviceDisconnected(deviceID: deviceID)
        }
        return TrailError(
            code: .deviceNotReady,
            message: diagnostic.message,
            retryable: true,
            details: [
                .init(key: "reason", value: diagnostic.code),
                .init(key: "deviceId", value: deviceID.rawValue),
            ] + diagnostic.fields.map { .init(key: $0.key, value: $0.value) }
        )
    }

    /// The device was unlocked and the capability is still starting.
    static func deviceUnlocking(capability: String) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device was just unlocked and Trail is still preparing it. Retry in a few seconds.",
            retryable: true,
            details: [
                .init(key: "reason", value: "device_unlocking"),
                .init(key: "capability", value: capability),
            ]
        )
    }
}
