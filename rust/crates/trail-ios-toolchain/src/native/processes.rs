use std::io;
use std::mem::{MaybeUninit, size_of};

use crate::boot_identity::HostProcessIdentity;

/// Every process id of the host.
pub fn all_process_ids() -> io::Result<Vec<i32>> {
    // SAFETY: the listing gets a null buffer of size zero, or one as long as it is told.
    let pids = process_ids(|buffer, bytes| unsafe { libc::proc_listallpids(buffer, bytes) })?;
    if pids.is_empty() { Err(io::Error::last_os_error()) } else { Ok(pids) }
}

/// The processes `parent` started, without reading the rest of the host's table. Empty when there
/// is none, or no such parent.
pub fn child_process_ids(parent: i32) -> io::Result<Vec<i32>> {
    // SAFETY: as above.
    process_ids(|buffer, bytes| unsafe { libc::proc_listchildpids(parent, buffer, bytes) })
}

fn process_ids(list: impl Fn(*mut libc::c_void, libc::c_int) -> libc::c_int) -> io::Result<Vec<i32>> {
    // A null buffer of size zero asks for the number of processes.
    let estimated = usize::try_from(list(std::ptr::null_mut(), 0))
        .ok()
        .filter(|count| *count > 0)
        .ok_or_else(io::Error::last_os_error)?;
    // Room for processes started between the size query and the listing.
    let mut pids = vec![0_i32; estimated + 64];
    let bytes = libc::c_int::try_from(pids.len() * size_of::<i32>()).map_err(io::Error::other)?;
    let count = usize::try_from(list(pids.as_mut_ptr().cast(), bytes)).map_err(|_| io::Error::last_os_error())?;
    pids.truncate(count);
    pids.retain(|pid| *pid > 0);
    Ok(pids)
}

/// The arguments `pid` was started with; `None` when they cannot be read.
pub fn process_arguments(pid: i32) -> Option<Vec<String>> {
    parse_process_arguments(&arguments_and_environment(pid)?)
}

/// Whether `pid` was started with `entry` (`NAME=value`) in its environment.
pub fn process_environment_contains(pid: i32, entry: &str) -> bool {
    arguments_and_environment(pid)
        .is_some_and(|buffer| buffer.split(|byte| *byte == 0).any(|string| string == entry.as_bytes()))
}

/// `KERN_PROCARGS2` of `pid`: its arguments and environment, NUL-terminated strings one after the
/// other.
fn arguments_and_environment(pid: i32) -> Option<Vec<u8>> {
    let mut name = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size = 0;
    // SAFETY: the name has three entries and a null buffer asks only for the size.
    let status =
        unsafe { libc::sysctl(name.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) };
    if status != 0 || size <= size_of::<i32>() {
        return None;
    }
    let mut buffer = vec![0_u8; size];
    // SAFETY: the buffer is `size` long and the kernel writes at most that, then stores what it wrote.
    let status =
        unsafe { libc::sysctl(name.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) };
    if status != 0 {
        return None;
    }
    buffer.truncate(size);
    Some(buffer)
}

/// `KERN_PROCARGS2`: the argument count, the executable's path, NUL padding, then the arguments.
pub fn parse_process_arguments(buffer: &[u8]) -> Option<Vec<String>> {
    let (count, rest) = buffer.split_first_chunk::<4>()?;
    let count = usize::try_from(i32::from_ne_bytes(*count)).ok().filter(|count| *count > 0)?;
    let path = rest.iter().position(|byte| *byte == 0)?;
    let first = path + rest[path..].iter().position(|byte| *byte != 0)?;
    let arguments: Vec<String> = rest[first..]
        .split(|byte| *byte == 0)
        .take(count)
        .map(|bytes| String::from_utf8_lossy(bytes).into_owned())
        .collect();
    (arguments.len() == count).then_some(arguments)
}

/// The process id with its kernel start time, which together never repeat.
pub(crate) fn process_identity(pid: i32) -> Option<HostProcessIdentity> {
    if pid <= 0 {
        return None;
    }
    let mut information = MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let expected = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
    // SAFETY: the buffer is one `proc_bsdinfo`, which is what this flavor writes.
    let written =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, information.as_mut_ptr().cast(), expected) };
    if written != expected {
        return None;
    }
    // SAFETY: the kernel filled the whole structure, checked above; it is plain integers.
    let information = unsafe { information.assume_init() };
    (information.pbi_pid == u32::try_from(pid).ok()?).then_some(HostProcessIdentity {
        pid,
        start_seconds: information.pbi_start_tvsec,
        start_microseconds: information.pbi_start_tvusec,
    })
}
