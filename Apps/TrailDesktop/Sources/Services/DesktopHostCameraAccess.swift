import AVFoundation

/// macOS's camera grant for Trail. Asked only from an explicit user action.
enum DesktopHostCameraAccess {
    @Sendable
    static func request() async {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined else { return }
        _ = await AVCaptureDevice.requestAccess(for: .video)
    }
}
