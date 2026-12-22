//! Whether this computer has a usable network path, as the system reports it.

use trail_base::EventStream;

#[cfg(target_os = "macos")]
mod native;

/// The current state first, then each change, until the stream is dropped. `None` where nothing on
/// this system tells.
pub fn reachability() -> Option<EventStream<bool>> {
    #[cfg(target_os = "macos")]
    return native::reachability();
    #[cfg(not(target_os = "macos"))]
    return None;
}
