import Foundation

/// The identifier usbmuxd reports for an Apple device, checked at the boundary where it first enters the daemon.
///
/// The value comes from outside the process (usbmuxd's `SerialNumber`) and ends up in file names (crash cursors,
/// pulled reports), so it is never used as a path component unless it is well formed. Real devices report 40 hex
/// digits (older hardware) or `8hex-16hex` (A12 and newer, the form `ioreg` prints).
public enum IOSDeviceUDID {
    private static let hex = Set("0123456789abcdefABCDEF")

    /// True for the two formats real hardware reports.
    public static func isWellFormed(_ value: String) -> Bool {
        let scalars = Array(value)
        if scalars.count == 40 { return scalars.allSatisfy(hex.contains) }
        guard scalars.count == 25, scalars[8] == "-" else { return false }
        return scalars[..<8].allSatisfy(hex.contains) && scalars[9...].allSatisfy(hex.contains)
    }

    /// True when `value` is safe as one path component: ASCII letters, digits and `-` only, bounded in length.
    /// Weaker than `isWellFormed` on purpose: the stores that build file names accept any identifier that cannot
    /// escape their directory, so a fixture or a future format never becomes a path traversal.
    public static func isPathSafe(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D
        }
    }
}
