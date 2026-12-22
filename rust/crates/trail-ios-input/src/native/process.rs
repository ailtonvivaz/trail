//! The host's view of guest processes, which are host processes.

/// The path of the executable `process_id` runs.
pub(crate) fn executable_path(process_id: i32) -> std::io::Result<String> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize * 4];
    // SAFETY: the buffer is valid for the length passed.
    let length = unsafe { libc::proc_pidpath(process_id, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    if length <= 0 {
        return Err(std::io::Error::last_os_error());
    }
    buffer.truncate(length as usize);
    Ok(String::from_utf8_lossy(&buffer).into_owned())
}

/// The host's monotonic tick count, as HID timestamps carry it.
pub(crate) fn absolute_time() -> u64 {
    unsafe extern "C" {
        safe fn mach_absolute_time() -> u64;
    }
    mach_absolute_time()
}
