import TrailRuntime

extension IOSDeviceAdapter: DeviceShellFrameProvider {
    /// The portrait DeviceKit shell of the iPhone's hardware model, without a Session. A model Xcode
    /// has no device type for answers nil (logged once in debug by the device type source).
    public func resolveShellFrame(_ deviceID: DeviceID) async throws -> PlatformDeviceFrame? {
        let device = try await resolveDevice(deviceID)
        guard let frame = deviceFrames.frame(for: device) else { return nil }
        return try await frame.resolveShell()
    }
}
