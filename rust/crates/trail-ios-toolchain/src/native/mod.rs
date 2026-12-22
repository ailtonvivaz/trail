//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

mod block_signature;
mod core_simulator;
mod library;
mod object;
mod processes;

pub use block_signature::*;
pub use core_simulator::*;
pub use library::*;
pub use object::*;
pub use processes::*;

/// Sends `signal` to one process.
pub(crate) fn send_signal(pid: u32, signal: libc::c_int) -> std::io::Result<()> {
    let pid = libc::pid_t::try_from(pid).map_err(std::io::Error::other)?;
    // SAFETY: `kill` takes two integers and touches no memory of this process.
    if unsafe { libc::kill(pid, signal) } == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}
