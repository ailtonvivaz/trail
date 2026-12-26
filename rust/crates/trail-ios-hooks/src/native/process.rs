use std::io;

/// Whether the process exists: signalling it works, or is refused only for lack of permission.
pub fn process_exists(pid: i32) -> bool {
    // SAFETY: signal 0 only checks; `kill` takes two integers and touches no memory.
    let status = unsafe { libc::kill(pid, 0) };
    status == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// The path of the executable `pid` runs.
pub fn executable_path(pid: i32) -> io::Result<String> {
    let mut buffer = vec![0_u8; libc::PATH_MAX as usize * 4];
    let size = u32::try_from(buffer.len()).map_err(io::Error::other)?;
    // SAFETY: the buffer is `size` bytes long and lives through the call.
    let length = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), size) };
    let length = usize::try_from(length).ok().filter(|length| *length > 0).ok_or_else(io::Error::last_os_error)?;
    buffer.truncate(length);
    Ok(String::from_utf8_lossy(&buffer).into_owned())
}
