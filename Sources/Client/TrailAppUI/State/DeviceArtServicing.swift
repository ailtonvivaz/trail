import Foundation
import TrailClient
import TrailMirror

/// The shell art the daemon downloaded (`deviceArt` topic). A frame request never
/// waits for it, so a frame or a fold's 3D model that lacked the art is drawn again when it lands.
public protocol DeviceArtServicing: Sendable {
    func observeDeviceArt() async -> AsyncThrowingStream<AppObserved<DeviceArtState>, any Error>
}

extension DeviceArtServicing {
    /// Services without the observation channel: nothing ever lands. Never a timer.
    public func observeDeviceArt() async -> AsyncThrowingStream<AppObserved<DeviceArtState>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// What the device's frame needs from the daemon: the shell it resolves and the art it downloads.
public protocol DeviceFrameServicing: DeviceArtServicing {
    func resolveDeviceFrame(deviceID: String) async throws -> MirrorDeviceFrame
}
