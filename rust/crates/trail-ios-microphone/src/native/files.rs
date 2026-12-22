use std::ffi::{CString, OsString};
use std::io;
use std::os::unix::ffi::{OsStrExt as _, OsStringExt as _};
use std::path::{Path, PathBuf};

/// Creates a folder only this user can read, from a template ending in `XXXXXX`.
pub(crate) fn make_temporary_directory(template: &Path) -> io::Result<PathBuf> {
    let mut bytes = CString::new(template.as_os_str().as_bytes()).map_err(io::Error::other)?.into_bytes_with_nul();
    // SAFETY: the buffer is a NUL-terminated string that `mkdtemp` rewrites in place.
    let created = unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) };
    if created.is_null() {
        return Err(io::Error::last_os_error());
    }
    bytes.pop();
    Ok(PathBuf::from(OsString::from_vec(bytes)))
}

/// The executable `pid` runs.
pub(crate) fn executable_path(pid: i32) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    let mut buffer = vec![0_u8; 4 * libc::PATH_MAX as usize];
    let size = u32::try_from(buffer.len()).ok()?;
    // SAFETY: the buffer is `size` long and the kernel writes at most that.
    let length = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), size) };
    let length = usize::try_from(length).ok().filter(|length| *length > 0)?;
    buffer.truncate(length);
    Some(String::from_utf8_lossy(&buffer).into_owned())
}
