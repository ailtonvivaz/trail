import Foundation
import TrailClient

/// The device's own rotate-automatically setting: only a physical device, whose
/// sensor is in the user's hand, has one. The same daemon calls back the CLI (`trail rotation`)
/// and the MCP (`get_rotation_lock`/`set_rotation_lock`), so the three cannot drift.
public protocol RotationLockServicing: Sendable {
    /// Turns the setting on (`automatic`, which also settles a lock Trail made) or locks the
    /// rotation where it is; the state read back.
    func setRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockState

    /// The setting the daemon pushes (`rotationLock` topic): the current reading, then every
    /// change, by anyone (the device's quick setting, another tool, Trail's own turn). A failed
    /// reading is a value, not the end; a device without the setting reads unavailable.
    func observeRotationLock(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error>
}

extension RotationLockServicing {
    /// Doubles that never exercise the rotation lock inherit the refusal.
    public func setRotationLock(deviceID _: String, automatic _: Bool) async throws -> DeviceRotationLockState {
        throw TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable.")
    }

    /// Services without the observation channel: one unavailable reading, then the end.
    public func observeRotationLock(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.value(.failure(
                TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable.")
            )))
            continuation.finish()
        }
    }
}
