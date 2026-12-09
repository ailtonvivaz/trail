import CTrailIDevice
import TrailIOSDevice
import TrailLogging
import TrailRuntime

/// The ABI of the Rust library this Swift side was written for; a library with another one is
/// refused.
public enum TrailIDeviceLibrary {
    public static let expectedABIVersion: UInt32 = 20
    private static let logger = TrailLogger(.ios, "idevice-library")

    /// The `transport` argument of the library's UDID-based calls (`TRAIL_IDEVICE_TRANSPORT_*`): 0 = USB, 1 = network.
    static func transportCode(_ transport: DeviceTransport) -> UInt32 {
        transport == .usb ? 0 : 1
    }

    /// The ABI of the linked library, for the Doctor's `idevice_library` check.
    public static func linkedABIVersion() -> UInt32 {
        trail_idevice_abi_version()
    }

    /// Whether the linked library speaks `expectedABIVersion`; logs the mismatch once per call.
    static func isCompatible() -> Bool {
        let linked = trail_idevice_abi_version()
        guard linked == expectedABIVersion else {
            logger.warning(
                "trail-idevice ABI mismatch",
                ["linked": .public(Int(linked)), "expected": .public(Int(expectedABIVersion))]
            )
            return false
        }
        return true
    }
}
