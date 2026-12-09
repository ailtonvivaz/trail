import TrailClient

/// How a physical Android device is shown held, in clockwise quarter turns on screen.
///
/// Turning the device from Trail is a turn of the DEVICE, always allowed: it locks the rotation at
/// that turn. An app that keeps its own orientation (portrait only) does not redraw, so the
/// interface's turn (`contentRotation`) never follows; the device still shows turned, with the
/// picture as the app drew it lying inside, as on a real phone held sideways. The hold therefore
/// comes from the rotation lock, never from what the app drew; following its sensor, from how the
/// Runner reads the device held (a turn by hand), as on the iPhone.
public enum PhysicalAndroidHold {
    /// - Parameters:
    ///   - asked: the turn the rotate buttons just asked for, until the device answers.
    ///   - lock: the device's rotation lock as last read; nil when unread or unavailable.
    ///   - contentTurns: the interface's turn as the screen geometry reports it.
    ///   - physicalTurns: how the device is held, as the screen geometry reports it (the Runner's
    ///     accelerometer, lying flat keeps the last upright or landscape reading).
    public static func heldTurns(asked: Int?, lock: DeviceRotationLockState?, contentTurns: Int?, physicalTurns: Int? = nil) -> Int? {
        if let asked { return asked }
        // Locked: the device is held where the lock says, whatever the app draws.
        if let lock, !lock.automatic, let locked = lock.lockedTurns { return turns(lockedAt: locked) }
        // Following its sensor (or unread): how it is held, else what the interface drew.
        return physicalTurns ?? contentTurns
    }

    /// Clockwise quarter turns on screen of a held orientation; nil for flat or unknown.
    public static func turns(held orientation: String?) -> Int? {
        switch orientation {
        case "portrait": 0
        case "landscapeRight": 1
        case "portraitUpsideDown": 2
        case "landscapeLeft": 3
        default: nil
        }
    }

    /// Whether the device answered the asked turn: the lock took it, or the interface drew it.
    public static func answers(asked: Int, lock: DeviceRotationLockState?, contentTurns: Int?) -> Bool {
        if let lock, !lock.automatic, let locked = lock.lockedTurns, turns(lockedAt: locked) == asked {
            return true
        }
        return contentTurns == asked
    }

    /// `Surface.ROTATION_*` counts the interface's turn counterclockwise against the device; the
    /// device on screen turns the other way.
    public static func turns(lockedAt surfaceRotation: Int) -> Int {
        (4 - surfaceRotation % 4) % 4
    }
}
