import TrailAppUI

/// The Desktop's device model read as the shared cable events read a device.
extension DesktopDevice: CableTrackedDevice {
    var isPhysicalDevice: Bool { isPhysical }
    var hasUSBRoute: Bool { transports.contains(.usb) }
    var hasNetworkRoute: Bool { transports.contains(.network) }
}

extension DesktopDevice: WifiConnectionDevice {
    var isHeldByOtherTrail: Bool { holder != nil }
    var isUsageFree: Bool { (usage?.state ?? .free) == .free }
}
