//! The kernel's account of the Mac's processes and memory pressure.
#![allow(unsafe_code)]

use std::ffi::CStr;
use std::mem::{MaybeUninit, size_of};

pub(crate) fn parent_pid(pid: i32) -> Option<i32> {
    let mut information = MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let expected = size_of::<libc::proc_bsdinfo>() as i32;
    // SAFETY: the buffer is a `proc_bsdinfo` and its exact size is passed.
    let read = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, information.as_mut_ptr().cast(), expected) };
    if read != expected {
        return None;
    }
    // SAFETY: the kernel filled the whole structure, which is plain integers.
    let information = unsafe { information.assume_init() };
    Some(information.pbi_ppid.cast_signed())
}

/// Zero when the process cannot be read.
pub(crate) fn physical_footprint(pid: i32) -> u64 {
    let mut usage = MaybeUninit::<libc::rusage_info_v4>::zeroed();
    // SAFETY: the buffer is the structure the `RUSAGE_INFO_V4` flavor fills.
    let result = unsafe { libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V4, usage.as_mut_ptr().cast()) };
    if result != 0 {
        return 0;
    }
    // SAFETY: zeroed and then filled by the kernel; every field is an integer.
    unsafe { usage.assume_init() }.ri_phys_footprint
}

pub(crate) fn process_name(pid: i32) -> Option<String> {
    let mut buffer = [0u8; 1024];
    // SAFETY: the buffer's own length is passed.
    let length = unsafe { libc::proc_name(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    if length <= 0 {
        return None;
    }
    CStr::from_bytes_until_nul(&buffer).ok().map(|name| name.to_string_lossy().into_owned())
}

/// Zero when the load cannot be read.
pub(crate) fn load_average_1m() -> f64 {
    let mut loads = [0f64; 3];
    // SAFETY: room for the three samples asked for.
    let read = unsafe { libc::getloadavg(loads.as_mut_ptr(), 3) };
    if read > 0 { loads[0] } else { 0.0 }
}

/// Zero when the swap use cannot be read.
pub(crate) fn swap_used_bytes() -> u64 {
    let mut usage = MaybeUninit::<libc::xsw_usage>::zeroed();
    let mut size = size_of::<libc::xsw_usage>();
    // SAFETY: the name is NUL terminated, the buffer is an `xsw_usage` of the size passed, and no
    // new value is written.
    let result = unsafe {
        libc::sysctlbyname(c"vm.swapusage".as_ptr(), usage.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0)
    };
    if result != 0 {
        return 0;
    }
    // SAFETY: zeroed and then filled by the kernel; every field is an integer.
    unsafe { usage.assume_init() }.xsu_used
}

/// Sends `SIGTERM` to one process. A pid that is not positive names a group, and is refused.
pub(crate) fn terminate(pid: i32) -> std::io::Result<()> {
    if pid <= 0 {
        return Err(std::io::Error::from_raw_os_error(libc::EINVAL));
    }
    // SAFETY: a plain system call on a positive pid.
    if unsafe { libc::kill(pid, libc::SIGTERM) } == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}
