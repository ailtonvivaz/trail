import Foundation
import TrailMirror

/// The guidance of a physical device the Mac cannot use yet (`PhysicalDeviceGuidance`, shared with
/// the mobile app), read from the Desktop's device.
typealias DesktopPhysicalDeviceGuidance = PhysicalDeviceGuidance

extension PhysicalDeviceGuidance {
    init?(device: DesktopDevice) {
        guard device.isPhysical, device.state == .unavailable || device.state == .unknown else {
            return nil
        }
        self.init(Device(
            diagnosticCode: device.diagnosticCode,
            isAndroid: device.platform == .android,
            minimumVersion: device.diagnosticMinimumVersion,
            usageRequested: device.usage?.requested == true,
            isDisconnected: device.displayState == .disconnected,
            lastReachedOverNetwork: device.lastTransport == .network
        ))
    }

    /// `minimumVersion` is the daemon's own number for `os_version_unsupported`: the iOS major version
    /// or the Android SDK level.
    init?(code: String?, platform: DesktopDevicePlatform, minimumVersion: Int? = nil) {
        self.init(code: code, isAndroid: platform == .android, minimumVersion: minimumVersion)
    }
}
