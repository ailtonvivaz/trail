//! Read-only lookups in the Mac's process table that work for processes of other users too, such
//! as `coreaudiod`. Nothing here needs a permission.

use std::mem::{MaybeUninit, size_of};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

// Offsets in `struct kinfo_proc` on 64-bit macOS, which `libc` does not declare.
const KINFO_PROC_SIZE: usize = 648;
const START_SECONDS_OFFSET: usize = 0;
const START_MICROSECONDS_OFFSET: usize = 8;
const COMMAND_OFFSET: usize = 243;
const COMMAND_SIZE: usize = 17;

/// What the kernel says about one process.
pub struct KernelProcess {
    /// `p_comm`, up to 16 characters.
    pub name: Option<String>,
    pub started: Option<SystemTime>,
}

pub fn kernel_process(pid: i32) -> Option<KernelProcess> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROC, libc::KERN_PROC_PID, pid];
    let mut record = [0_u8; KINFO_PROC_SIZE];
    let mut size = record.len();
    // SAFETY: the name has four entries and the buffer is `size` long.
    let status =
        unsafe { libc::sysctl(mib.as_mut_ptr(), 4, record.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) };
    if status != 0 || size == 0 {
        return None;
    }
    let command = &record[COMMAND_OFFSET..COMMAND_OFFSET + COMMAND_SIZE];
    let length = command.iter().position(|byte| *byte == 0).unwrap_or(command.len());
    let name = String::from_utf8_lossy(&command[..length]).into_owned();
    let seconds = i64::from_ne_bytes(record[START_SECONDS_OFFSET..START_SECONDS_OFFSET + 8].try_into().ok()?);
    let microseconds =
        i32::from_ne_bytes(record[START_MICROSECONDS_OFFSET..START_MICROSECONDS_OFFSET + 4].try_into().ok()?);
    let started = u64::try_from(seconds).ok().filter(|seconds| *seconds > 0).map(|seconds| {
        UNIX_EPOCH + Duration::from_secs(seconds) + Duration::from_micros(u64::try_from(microseconds).unwrap_or(0))
    });
    Some(KernelProcess { name: (!name.is_empty()).then_some(name), started })
}

pub fn parent_process_id(pid: i32) -> Option<i32> {
    let mut information = MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let expected = size_of::<libc::proc_bsdinfo>() as i32;
    // SAFETY: the buffer is a `proc_bsdinfo` and its exact size is passed.
    let written =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, information.as_mut_ptr().cast(), expected) };
    if written != expected {
        return None;
    }
    // SAFETY: the kernel filled the whole record.
    let information = unsafe { information.assume_init() };
    i32::try_from(information.pbi_ppid).ok()
}

/// `KERN_PROCARGS2` flattened to one string: an identifier is searched for, not parsed.
pub fn flattened_arguments(pid: i32) -> String {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size = 0;
    // SAFETY: the name has three entries and a null buffer asks only for the size.
    let status = unsafe { libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) };
    if status != 0 || size == 0 {
        return String::new();
    }
    let mut buffer = vec![0_u8; size];
    // SAFETY: the buffer is `size` long and the kernel writes at most that.
    let status =
        unsafe { libc::sysctl(mib.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) };
    if status != 0 {
        return String::new();
    }
    buffer.truncate(size);
    for byte in &mut buffer {
        if *byte == 0 {
            *byte = b' ';
        }
    }
    String::from_utf8_lossy(&buffer).into_owned()
}
