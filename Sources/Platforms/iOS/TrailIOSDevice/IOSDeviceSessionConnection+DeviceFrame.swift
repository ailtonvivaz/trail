import TrailIOSDeviceFrame
import TrailRuntime

extension IOSDeviceSessionConnection: DeviceFrameOutputConnection {
    /// The live shell, drawn for the screen geometry the Session reads now (the same geometry that
    /// fences the mirror). Nil when the device's model has no DeviceKit chrome. `screenGeometry()`
    /// refuses a closed Session, so a frame is never resolved for a connection that is gone.
    public func resolveDeviceFrame() async throws -> PlatformDeviceFrame? {
        guard let deviceFrameResolver else { return nil }
        let geometry = try await screenGeometry()
        return try await deviceFrameResolver.resolve(screenGeometry: geometry)
    }
}
