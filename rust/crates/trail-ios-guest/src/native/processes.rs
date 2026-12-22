use std::io;

/// Sends `signal` to one process.
pub fn send_signal(pid: u32, signal: libc::c_int) -> io::Result<()> {
    let pid = libc::pid_t::try_from(pid).map_err(io::Error::other)?;
    // SAFETY: `kill` takes two integers and touches no memory of this process.
    if unsafe { libc::kill(pid, signal) } == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

/// The path of the executable `pid` runs.
pub fn executable_path(pid: i32) -> io::Result<String> {
    let mut buffer = vec![0_u8; libc::PATH_MAX as usize * 4];
    let size = u32::try_from(buffer.len()).map_err(io::Error::other)?;
    // SAFETY: the buffer is `size` long and lives through the call.
    let length = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), size) };
    let length = usize::try_from(length).ok().filter(|length| *length > 0).ok_or_else(io::Error::last_os_error)?;
    buffer.truncate(length);
    Ok(String::from_utf8_lossy(&buffer).into_owned())
}
