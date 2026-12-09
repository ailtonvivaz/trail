/// Platform capability of a Session whose device can be turned: one contract for every device,
/// foldable or not; how the platform turns it (a foldable through its fold, a classic simulator
/// through its own orientation event) is the provider's business.
public protocol DeviceOrientationConnection: DeviceSessionConnection {
    /// Holds the device in `orientation` and returns once the platform took it, without waiting
    /// for the guest to redraw; the screen geometry reports the turn.
    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws
}

public extension DevicePhysicalOrientation {
    /// An orientation a device can be held in: upright or landscape, never flat or unknown.
    func validatedHeld() throws -> DevicePhysicalOrientation {
        switch self {
        case .portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight:
            return self
        case .faceUp, .faceDown, .unknown:
            throw TrailError(
                code: .invalidArgument,
                message: "A device can be held only portrait, portraitUpsideDown, landscapeLeft or landscapeRight.",
                details: [.init(key: "orientation", value: rawValue)]
            )
        }
    }
}
