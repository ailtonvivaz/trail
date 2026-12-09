/// The device's own "rotate automatically" setting: whether the guest follows its sensor, or
/// holds the interface in the turn somebody locked it at.
///
/// The setting belongs to the device (the user, an app or another tool may have changed it); Trail
/// only knows how to undo what it changed itself. `changedByTrail` says a restoration journal
/// exists for this device: Trail locked the rotation (turning the device through
/// `DeviceOrientationConnection` locks it) and gives the user's own setting back when the Session
/// ends, or when `setRotationAutomatic(true)` finishes that restoration earlier.
public struct DeviceRotationLock: Codable, Sendable, Hashable {
    /// The guest rotates the interface by its sensor.
    public let automatic: Bool
    /// Trail changed the setting and still owes the user its restoration.
    public let changedByTrail: Bool
    /// The quarter turns (0...3, `Surface.ROTATION_*`) the interface is locked at; `nil` while the
    /// rotation is automatic.
    public let lockedTurns: Int?

    public init(automatic: Bool, changedByTrail: Bool, lockedTurns: Int?) {
        self.automatic = automatic
        self.changedByTrail = changedByTrail
        self.lockedTurns = lockedTurns
    }
}

/// Platform capability of a Session whose device has its own rotation lock, a physical Android
/// device (the sensor is in the user's hand). Simulators and emulators turn through
/// `DeviceOrientationConnection` and do not conform.
public protocol DeviceRotationLockConnection: DeviceSessionConnection {
    /// The setting as the device has it now (a host read, no Runner needed).
    func rotationLock() async throws -> DeviceRotationLock

    /// `true` hands the rotation back to the sensor and, when Trail had changed it, finishes
    /// restoring the user's own setting; `false` locks it at the rotation the device has now.
    /// Returns once the device took it.
    func setRotationAutomatic(_ automatic: Bool) async throws
}

/// A rotation lock connection that can tell when the setting may have changed, so an observer
/// re-reads it on a platform signal instead of on a timer.
///
/// A signal carries no value, only "read again"; it may fire for a change the read does not show
/// (the reader drops equal values), and should not miss one it can see.
public protocol DeviceRotationLockChangeObserving: DeviceRotationLockConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; it ends by itself when the
    /// platform source or the Session goes away.
    func rotationLockChanges() async throws -> AsyncStream<Void>
}

/// A rotation lock read with the Session that answered it.
public struct DeviceRotationLockObservation: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let state: DeviceRotationLock

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, state: DeviceRotationLock) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
    }
}
