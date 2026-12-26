//! What `libproc` says about one process.

use std::mem::{MaybeUninit, size_of};

/// `struct socket_fdinfo` of `<sys/proc_info.h>`: its size, and where the address family and the
/// socket state are.
const SOCKET_INFO_BYTES: usize = 792;
const SOCKET_FAMILY_OFFSET: usize = 184;
const SOCKET_STATE_OFFSET: usize = 192;
const PROC_PIDFDSOCKETINFO: libc::c_int = 3;
const SOI_S_ISCONNECTED: i16 = 0x0002;

#[derive(Debug, Clone, Copy)]
pub struct ResourceUsage {
    pub physical_footprint_bytes: u64,
    pub peak_physical_footprint_bytes: u64,
    pub wired_memory_bytes: u64,
    pub disk_read_bytes: u64,
    pub disk_written_bytes: u64,
}

#[derive(Debug, Clone, Copy)]
pub struct FileDescriptors {
    pub count: i64,
    /// Internet sockets; `None` when some descriptor could not be inspected.
    pub open_socket_count: Option<i64>,
    pub established_connection_count: Option<i64>,
}

#[derive(Debug, Clone, Copy)]
pub struct ProcessSnapshot {
    pub cpu_nanoseconds: u64,
    pub resident_memory_bytes: u64,
    pub virtual_memory_bytes: u64,
    pub thread_count: i32,
    pub running_thread_count: i32,
    pub resource_usage: Option<ResourceUsage>,
    pub file_descriptors: Option<FileDescriptors>,
}

pub fn process_snapshot(pid: i32) -> Option<ProcessSnapshot> {
    let mut info = MaybeUninit::<libc::proc_taskinfo>::zeroed();
    let expected = libc::c_int::try_from(size_of::<libc::proc_taskinfo>()).ok()?;
    // SAFETY: the buffer is `expected` bytes long and the kernel writes at most that.
    let received = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTASKINFO, 0, info.as_mut_ptr().cast(), expected) };
    if received != expected {
        return None;
    }
    // SAFETY: a structure of integers, zeroed and then filled by the kernel.
    let info = unsafe { info.assume_init() };
    let cpu = info.pti_total_user.checked_add(info.pti_total_system)?;
    if info.pti_resident_size == 0 {
        return None;
    }
    Some(ProcessSnapshot {
        cpu_nanoseconds: cpu,
        resident_memory_bytes: info.pti_resident_size,
        virtual_memory_bytes: info.pti_virtual_size,
        thread_count: info.pti_threadnum,
        running_thread_count: info.pti_numrunning,
        resource_usage: resource_usage(pid),
        file_descriptors: file_descriptors(pid),
    })
}

fn resource_usage(pid: i32) -> Option<ResourceUsage> {
    let mut info = MaybeUninit::<libc::rusage_info_v4>::zeroed();
    // SAFETY: the flavor names the structure the buffer holds.
    let status = unsafe { libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V4, info.as_mut_ptr().cast()) };
    if status != 0 {
        return None;
    }
    // SAFETY: a structure of integers, zeroed and then filled by the kernel.
    let info = unsafe { info.assume_init() };
    Some(ResourceUsage {
        physical_footprint_bytes: info.ri_phys_footprint,
        peak_physical_footprint_bytes: info.ri_lifetime_max_phys_footprint,
        wired_memory_bytes: info.ri_wired_size,
        disk_read_bytes: info.ri_diskio_bytesread,
        disk_written_bytes: info.ri_diskio_byteswritten,
    })
}

fn file_descriptors(pid: i32) -> Option<FileDescriptors> {
    // SAFETY: a null buffer of size zero asks for the size of the table.
    let required = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    let required = usize::try_from(required).ok().filter(|bytes| *bytes > 0)?;
    let stride = size_of::<libc::proc_fdinfo>();
    let mut entries = vec![libc::proc_fdinfo { proc_fd: 0, proc_fdtype: 0 }; required / stride + 16];
    let size = libc::c_int::try_from(entries.len() * stride).ok()?;
    // SAFETY: the buffer is `size` bytes long and the kernel writes at most that.
    let received = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, entries.as_mut_ptr().cast(), size) };
    let count = usize::try_from(received).ok().filter(|bytes| *bytes > 0)? / stride;
    let mut open = 0;
    let mut established = 0;
    let mut complete = true;
    for entry in entries.iter().take(count) {
        if i32::try_from(entry.proc_fdtype).ok() != Some(libc::PROX_FDTYPE_SOCKET) {
            continue;
        }
        let Some((family, state)) = socket(pid, entry.proc_fd) else {
            complete = false;
            continue;
        };
        if family != libc::AF_INET && family != libc::AF_INET6 {
            continue;
        }
        open += 1;
        if state & SOI_S_ISCONNECTED != 0 {
            established += 1;
        }
    }
    Some(FileDescriptors {
        count: i64::try_from(count).ok()?,
        open_socket_count: complete.then_some(open),
        established_connection_count: complete.then_some(established),
    })
}

/// The address family and state of a socket descriptor.
fn socket(pid: i32, descriptor: i32) -> Option<(i32, i16)> {
    // Words keep the alignment the structure needs.
    let mut buffer = [0_u64; SOCKET_INFO_BYTES / 8];
    let size = libc::c_int::try_from(SOCKET_INFO_BYTES).ok()?;
    // SAFETY: the buffer is `size` bytes long and the kernel writes at most that.
    let received =
        unsafe { libc::proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, buffer.as_mut_ptr().cast(), size) };
    if received != size {
        return None;
    }
    // SAFETY: the buffer is initialized and any of its bytes is a valid `u8`.
    let bytes = unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), SOCKET_INFO_BYTES) };
    let family = i32::from_ne_bytes(bytes.get(SOCKET_FAMILY_OFFSET..SOCKET_FAMILY_OFFSET + 4)?.try_into().ok()?);
    let state = i16::from_ne_bytes(bytes.get(SOCKET_STATE_OFFSET..SOCKET_STATE_OFFSET + 2)?.try_into().ok()?);
    Some((family, state))
}
