public protocol ScreenOutputConnection: DeviceSessionConnection {
    func screenGeometry() async throws -> ScreenGeometry
    func captureScreenshot() async throws -> PlatformScreenshot
}
