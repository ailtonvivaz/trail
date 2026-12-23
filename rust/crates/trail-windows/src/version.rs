//! The version of Windows.
#![allow(unsafe_code)]

use std::mem::{size_of, zeroed};

use windows_sys::Wdk::System::SystemServices::RtlGetVersion;
use windows_sys::Win32::System::SystemInformation::OSVERSIONINFOW;

/// The system's version, such as `10.0.26100`. `GetVersionEx` answers for the version a program
/// declares support for; this one answers for the system.
pub fn system_version() -> Option<String> {
    // SAFETY: the structure is plain integers, for which zero is a value.
    let mut version: OSVERSIONINFOW = unsafe { zeroed() };
    version.dwOSVersionInfoSize = size_of::<OSVERSIONINFOW>() as u32;
    // SAFETY: the structure says its own size and is written in place.
    let status = unsafe { RtlGetVersion(&mut version) };
    (status == 0).then(|| format!("{}.{}.{}", version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber))
}
