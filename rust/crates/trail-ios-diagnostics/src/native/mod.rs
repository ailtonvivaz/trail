//! The only code here that talks to the system, behind a safe interface.
#![allow(unsafe_code)]

mod digest;
mod kernel_queue;
mod process_info;

pub use digest::md5;
pub use kernel_queue::{KernelEvent, KernelQueue};
pub use process_info::{ProcessSnapshot, process_snapshot};

/// Sends `signal` to one process.
pub fn send_signal(pid: u32, signal: libc::c_int) -> std::io::Result<()> {
    let pid = libc::pid_t::try_from(pid).map_err(std::io::Error::other)?;
    // SAFETY: `kill` takes two integers and touches no memory of this process.
    if unsafe { libc::kill(pid, signal) } == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}

/// Whether no process has this pid.
pub fn process_is_gone(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the process exists; no memory is touched.
    let status = unsafe { libc::kill(pid, 0) };
    status == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}
