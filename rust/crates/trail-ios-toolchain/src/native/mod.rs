//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

#[cfg(target_os = "macos")]
mod block_signature;
#[cfg(target_os = "macos")]
mod core_simulator;
#[cfg(target_os = "macos")]
mod guest_process;
#[cfg(target_os = "macos")]
mod library;
#[cfg(target_os = "macos")]
mod object;
#[cfg(target_os = "macos")]
mod processes;

#[cfg(target_os = "macos")]
pub use block_signature::*;
#[cfg(target_os = "macos")]
pub use core_simulator::*;
#[cfg(target_os = "macos")]
pub use guest_process::*;
#[cfg(target_os = "macos")]
pub use library::*;
#[cfg(target_os = "macos")]
pub use object::*;
#[cfg(target_os = "macos")]
pub use processes::*;

/// Sends `signal` to one process.
#[cfg(unix)]
pub(crate) fn send_signal(pid: u32, signal: libc::c_int) -> std::io::Result<()> {
    let pid = libc::pid_t::try_from(pid).map_err(std::io::Error::other)?;
    // SAFETY: `kill` takes two integers and touches no memory of this process.
    if unsafe { libc::kill(pid, signal) } == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}
