//! Whether this computer has a usable network path, as the system reports it.

use trail_base::EventStream;

#[cfg(target_os = "macos")]
mod native;
#[cfg(target_os = "linux")]
mod netlink;
#[cfg(windows)]
mod windows;

/// The current state first, then each change, until the stream is dropped. `None` where nothing on
/// this system tells. Needs a Tokio runtime.
pub fn reachability() -> Option<EventStream<bool>> {
    #[cfg(target_os = "macos")]
    return native::reachability();
    #[cfg(target_os = "linux")]
    return netlink::reachability();
    #[cfg(windows)]
    return windows::reachability();
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    return None;
}
