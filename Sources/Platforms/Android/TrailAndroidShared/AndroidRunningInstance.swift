import TrailRuntime

/// One currently reachable Android device or emulator instance bound to a specific adb serial and
/// kernel boot identity. Shared by both emulator and physical Android Tool providers.
package struct AndroidRunningInstance: Sendable, Hashable {
    package let deviceID: DeviceID
    package let serial: String
    package let bootIdentity: String

    package init(deviceID: DeviceID, serial: String, bootIdentity: String) {
        self.deviceID = deviceID
        self.serial = serial
        self.bootIdentity = bootIdentity
    }
}

/// Session-scoped adb target exposed by a physical Android Session connection so Tool providers
/// address the exact adb transport and boot identity that the Session generation rides on.
package protocol AndroidToolsTargetConnection: DeviceSessionConnection {
    func androidToolsTarget() async throws -> AndroidRunningInstance
    func confirmAndroidToolsTarget(_ expected: AndroidRunningInstance) async throws
}
