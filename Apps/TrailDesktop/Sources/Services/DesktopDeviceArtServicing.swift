import Foundation
import TrailAppUI
import TrailClient

// The mirror (`DeviceFrameController`) and the video gallery (`CaptureLibrary`) follow the shell
// art the daemon downloads (`deviceArt` topic).
extension TrailDesktopService: DeviceFrameServicing {
    func observeDeviceArt() async -> AsyncThrowingStream<AppObserved<DeviceArtState>, any Error> {
        AppObservation.deviceArt(client)
    }
}
