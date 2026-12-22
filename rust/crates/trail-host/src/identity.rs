//! How a process proves who it is.
//!
//! A client trusts the registry only while the process that wrote it is still the same process:
//! a PID alone can be reused. The start identity pairs the PID with the process start time in a
//! host-specific format (`darwin:<pid>:<sec>:<usec>`, `linux:<pid>:<ticks>`,
//! `windows:<pid>:<creation filetime>`). The build identity tells which `traild` build is running,
//! so a client from one build does not quietly use a daemon from another: it is the executable's
//! Mach-O `LC_UUID` (`uuid:<32 hex>`), or its size and modification time where there is none.

use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

/// What can be said about a recorded process identity now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IdentityEvidence {
    Matching,
    MismatchProven,
    Indeterminate(&'static str),
}

/// The start identity of the running process.
pub fn current_process_start_identity() -> Option<String> {
    process_start_identity(std::process::id())
}

/// The start identity of process `pid`, `None` when it cannot be read.
pub fn process_start_identity(pid: u32) -> Option<String> {
    platform::start_identity(pid)
}

/// Compares the live identity of `pid` with `expected`.
pub fn evidence(pid: u32, expected: &str) -> IdentityEvidence {
    if pid == 0 {
        return IdentityEvidence::MismatchProven;
    }
    match platform::start_identity(pid) {
        Some(observed) if observed == expected => IdentityEvidence::Matching,
        Some(_) => IdentityEvidence::MismatchProven,
        None if !platform::is_alive(pid) => IdentityEvidence::MismatchProven,
        None => IdentityEvidence::Indeterminate("process_identity_unavailable"),
    }
}

/// The build identity of the executable at `path`.
pub fn build_identity_of(path: &Path) -> Option<String> {
    let resolved = std::fs::canonicalize(path).ok()?;
    if let Some(uuid) = mach_o_uuid(&resolved) {
        return Some(format!("uuid:{uuid}"));
    }
    let metadata = std::fs::metadata(&resolved).ok()?;
    let modified = metadata.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
    Some(format!("file:{}-{}", metadata.len(), modified.as_millis()))
}

/// The build identity of the running executable.
pub fn current_build_identity() -> Option<String> {
    build_identity_of(&std::env::current_exe().ok()?)
}

/// `LC_UUID` of a thin or universal 64-bit Mach-O as 32 lowercase hex digits. A universal binary
/// carries one UUID per slice; the first slice stands for the file.
pub fn mach_o_uuid(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let header = read_up_to(&mut file, 64 * 1024)?;
    match u32_at(&header, 0, false)? {
        0xFEED_FACF => uuid_in_thin_header(&header),
        // FAT_MAGIC read little-endian; the fat header itself is big-endian.
        0xBEBA_FECA => {
            if u32_at(&header, 4, true)? == 0 {
                return None;
            }
            let offset = u32_at(&header, 16, true)?;
            file.seek(SeekFrom::Start(u64::from(offset))).ok()?;
            uuid_in_thin_header(&read_up_to(&mut file, 64 * 1024)?)
        }
        _ => None,
    }
}

fn read_up_to(file: &mut std::fs::File, limit: u64) -> Option<Vec<u8>> {
    let mut buffer = Vec::new();
    file.take(limit).read_to_end(&mut buffer).ok()?;
    Some(buffer)
}

fn u32_at(data: &[u8], at: usize, big_endian: bool) -> Option<u32> {
    let bytes: [u8; 4] = data.get(at..at + 4)?.try_into().ok()?;
    Some(if big_endian { u32::from_be_bytes(bytes) } else { u32::from_le_bytes(bytes) })
}

fn uuid_in_thin_header(data: &[u8]) -> Option<String> {
    if u32_at(data, 0, false)? != 0xFEED_FACF {
        return None;
    }
    let count = u32_at(data, 16, false)?;
    let mut cursor = 32usize; // sizeof(mach_header_64)
    for _ in 0..count {
        let command = u32_at(data, cursor, false)?;
        let size = u32_at(data, cursor + 4, false)? as usize;
        if size < 8 {
            return None;
        }
        if command == 0x1B {
            return Some(crate::token::hex(data.get(cursor + 8..cursor + 24)?));
        }
        cursor += size;
    }
    None
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod platform {
    pub fn start_identity(pid: u32) -> Option<String> {
        let pid = i32::try_from(pid).ok()?;
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as i32;
        // SAFETY: `info` is a properly sized, writable proc_bsdinfo and `size` is its size.
        let read = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        (read == size && info.pbi_pid == pid as u32)
            .then(|| format!("darwin:{pid}:{}:{}", info.pbi_start_tvsec, info.pbi_start_tvusec))
    }

    pub fn is_alive(pid: u32) -> bool {
        let Ok(pid) = i32::try_from(pid) else { return false };
        // SAFETY: signal 0 only checks that the process exists and may be signalled.
        let result = unsafe { libc::kill(pid, 0) };
        result == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
    }
}

#[cfg(target_os = "linux")]
#[allow(unsafe_code)]
mod platform {
    pub fn start_identity(pid: u32) -> Option<String> {
        let contents = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // The command name may contain spaces and parentheses: fields start after the last ')'.
        let rest = &contents[contents.rfind(')')? + 1..];
        let ticks: u64 = rest.split_whitespace().nth(19)?.parse().ok()?;
        Some(format!("linux:{pid}:{ticks}"))
    }

    pub fn is_alive(pid: u32) -> bool {
        let Ok(pid) = i32::try_from(pid) else { return false };
        // SAFETY: signal 0 only checks that the process exists and may be signalled.
        let result = unsafe { libc::kill(pid, 0) };
        result == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
    }
}

#[cfg(windows)]
#[allow(unsafe_code)]
mod platform {
    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME};
    use windows_sys::Win32::System::Threading::{
        GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    pub fn start_identity(pid: u32) -> Option<String> {
        // SAFETY: OpenProcess returns null on failure; the handle is closed below.
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle.is_null() {
            return None;
        }
        let zero = FILETIME { dwLowDateTime: 0, dwHighDateTime: 0 };
        let (mut creation, mut exit, mut kernel, mut user) = (zero, zero, zero, zero);
        // SAFETY: all four out-pointers are valid FILETIME values.
        let ok = unsafe { GetProcessTimes(handle, &mut creation, &mut exit, &mut kernel, &mut user) };
        // SAFETY: `handle` came from OpenProcess and is closed exactly once.
        unsafe { CloseHandle(handle) };
        (ok != 0).then(|| {
            let ticks = (u64::from(creation.dwHighDateTime) << 32) | u64::from(creation.dwLowDateTime);
            format!("windows:{pid}:{ticks}")
        })
    }

    pub fn is_alive(pid: u32) -> bool {
        start_identity(pid).is_some()
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
mod platform {
    pub fn start_identity(_pid: u32) -> Option<String> { None }
    pub fn is_alive(_pid: u32) -> bool { true }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn own_identity_matches_itself() {
        let identity = current_process_start_identity().expect("identity");
        assert_eq!(evidence(std::process::id(), &identity), IdentityEvidence::Matching);
        assert_eq!(evidence(std::process::id(), "darwin:1:2:3"), IdentityEvidence::MismatchProven);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn test_binary_has_a_uuid() {
        let identity = current_build_identity().unwrap();
        assert!(identity.starts_with("uuid:") && identity.len() == 37, "{identity}");
    }
}
