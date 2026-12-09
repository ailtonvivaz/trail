import Foundation

/// The device's own "rotate automatically" setting. Only a physical Android
/// device has one; any other device fails `capability_unavailable` (its topic reads
/// `unavailable`).
public struct DeviceRotationLockState: Codable, Hashable, Sendable {
    /// The guest rotates the interface by its sensor ("Girar automaticamente" on).
    public let automatic: Bool
    /// Trail locked the rotation and still owes the user its restoration: it ends with the
    /// Session, or when the rotation is made automatic.
    public let changedByTrail: Bool
    /// The quarter turns (0...3) the interface is locked at; absent while automatic.
    public let lockedTurns: Int?

    public init(automatic: Bool, changedByTrail: Bool, lockedTurns: Int?) {
        self.automatic = automatic
        self.changedByTrail = changedByTrail
        self.lockedTurns = lockedTurns
    }
}

/// The rotation lock read (`deviceRotationLock`) or the state read back after a change
/// (`setDeviceRotationLock`).
public struct DeviceRotationLockResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let state: DeviceRotationLockState
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        state: DeviceRotationLockState,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.metadata = metadata
    }
}
