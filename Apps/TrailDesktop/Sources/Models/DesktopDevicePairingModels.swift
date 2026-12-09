import AppKit
import TrailAppUI
import TrailClient

enum DesktopPairingSheetState: Equatable {
    case choosing(PhysicalDevicePairingMethod)
    case waitingForScan(qr: NSImage, expiresAt: Date)
    case enteringCode
    case working(PhysicalDevicePairingState)
    case needsAddress
    /// The device id; the view resolves the name from the observed catalog, which may list it later.
    case connected(deviceID: String?)
    case failed(WirelessGuidance)
    case expired
}
