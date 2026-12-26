//! The identifier usbmuxd reports for an Apple device, checked at the boundary where it first enters
//! the daemon.
//!
//! The value comes from outside the process (usbmuxd's `SerialNumber`) and ends up in file names
//! (crash cursors, pulled reports), so it is never used as a path component unless it is well formed.
//! Real devices report 40 hex digits (older hardware) or `8hex-16hex` (A12 and newer, the form
//! `ioreg` prints).

pub struct IosDeviceUdid;

impl IosDeviceUdid {
    /// True for the two formats real hardware reports.
    pub fn is_well_formed(value: &str) -> bool {
        let bytes = value.as_bytes();
        let hex = |bytes: &[u8]| bytes.iter().all(u8::is_ascii_hexdigit);
        match bytes.len() {
            40 => hex(bytes),
            25 => bytes[8] == b'-' && hex(&bytes[..8]) && hex(&bytes[9..]),
            _ => false,
        }
    }

    /// True when `value` is safe as one path component: ASCII letters, digits and `-` only, bounded
    /// in length. Weaker than `is_well_formed` on purpose: the stores that build file names accept
    /// any identifier that cannot escape their directory, so a fixture or a future format never
    /// becomes a path traversal.
    pub fn is_path_safe(value: &str) -> bool {
        (1..=64).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    }
}
