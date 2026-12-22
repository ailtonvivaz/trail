//! The only code here that talks to the system, behind a safe interface.
#![allow(unsafe_code)]

use objc2::rc::Retained;
use objc2_foundation::{NSArray, NSError, NSNumber, NSString, NSURL, NSURLVolumeAvailableCapacityForImportantUsageKey};
use trail_ios_toolchain::native::pooled;

/// The space of the volume `path` lives on that is available for important usage, which counts
/// purgeable space. `None` when the system does not report it.
pub(crate) fn volume_free_bytes(path: &str) -> Result<Option<i64>, Retained<NSError>> {
    pooled(|| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(path));
        // SAFETY: a constant string Foundation exports, set before any code of this process runs.
        let key = unsafe { NSURLVolumeAvailableCapacityForImportantUsageKey };
        let values = url.resourceValuesForKeys_error(&NSArray::from_slice(&[key]))?;
        let value = values.objectForKey(key).and_then(|value| value.downcast::<NSNumber>().ok());
        Ok(value.map(|number| number.longLongValue()))
    })
}

/// Sends `signal` to every process of the group `leader` leads.
pub(crate) fn signal_process_group(leader: u32, signal: libc::c_int) -> std::io::Result<()> {
    let leader = libc::pid_t::try_from(leader).map_err(std::io::Error::other)?;
    // A group of 0 or 1 would name this process's own group or every process.
    if leader <= 1 {
        return Err(std::io::Error::other("not a process group of a child"));
    }
    // SAFETY: `kill` takes two integers and touches no memory of this process.
    if unsafe { libc::kill(-leader, signal) } == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}
