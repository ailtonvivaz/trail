//! How a process proves who it is.
//!
//! A client trusts the registry only while the process that wrote it is still the same process:
//! a PID alone can be reused. The start identity pairs the PID with the process start time in a
//! host-specific format (`darwin:<pid>:<sec>:<usec>`, `linux:<pid>:<ticks>`,
//! `windows:<pid>:<filetime>`); another host has none, so its identities are never proven. The build identity tells which `traild` build is running,
//! so a client from one build does not quietly use a daemon from another: it is the executable's
//! Mach-O `LC_UUID` (`uuid:<32 hex>`), or its size and modification time where there is none.

use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use crate::{DaemonProcessIdentityLookup, DaemonProcessIdentityReading, SystemDaemonProcessIdentityReader};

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
    let pid = i32::try_from(pid).ok()?;
    match SystemDaemonProcessIdentityReader.lookup(pid) {
        Ok(DaemonProcessIdentityLookup::Running(identity)) => Some(identity.raw_value),
        Ok(DaemonProcessIdentityLookup::NotRunning) | Err(_) => None,
    }
}

/// Compares the live identity of `pid` with `expected`.
pub fn evidence(pid: u32, expected: &str) -> IdentityEvidence {
    let Ok(pid) = i32::try_from(pid) else { return IdentityEvidence::MismatchProven };
    if pid <= 0 {
        return IdentityEvidence::MismatchProven;
    }
    match SystemDaemonProcessIdentityReader.lookup(pid) {
        Ok(DaemonProcessIdentityLookup::Running(observed)) if observed.raw_value == expected => {
            IdentityEvidence::Matching
        }
        Ok(DaemonProcessIdentityLookup::Running(_) | DaemonProcessIdentityLookup::NotRunning) => {
            IdentityEvidence::MismatchProven
        }
        Err(_) => IdentityEvidence::Indeterminate("process_identity_unavailable"),
    }
}

/// Where a shared `TrailKit` library sits relative to an executable, in the order the clients look.
const LIBRARIES_BESIDE: [&str; 4] = [
    "libTrailKit.dylib",
    "../Frameworks/TrailKit.framework/Versions/A/TrailKit",
    "../Frameworks/TrailKit.framework/TrailKit",
    "../lib/libTrailKit.dylib",
];

/// The build identity of the executable at `path`: its own, joined as `<executable>|<library>` with
/// that of the `TrailKit` library beside it. A client computes it from the files the same way and
/// replaces a daemon that registered another one, so the library counts even for a daemon that does
/// not load it.
pub fn build_identity_of(path: &Path) -> Option<String> {
    let resolved = std::fs::canonicalize(path).ok()?;
    let executable = file_identity(&resolved)?;
    let folder = resolved.parent()?;
    let library = LIBRARIES_BESIDE.iter().map(|place| folder.join(place)).find(|place| place.exists());
    Some(match library.and_then(|library| file_identity(&library)) {
        Some(library) => format!("{executable}|{library}"),
        None => executable,
    })
}

/// The identity of one file: its Mach-O UUID, or its size and modification time.
fn file_identity(path: &Path) -> Option<String> {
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
    if header.len() < 32 {
        return None;
    }
    match u32_at(&header, 0, false) {
        0xFEED_FACF => uuid_in_thin_header(&header),
        // FAT_MAGIC read little-endian; the fat header itself is big-endian.
        0xBEBA_FECA => {
            let count = u32_at(&header, 4, true);
            if count == 0 || header.len() < 8 + 20 {
                return None;
            }
            let offset = u32_at(&header, 8 + 8, true);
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

/// The four bytes at `at`, or `0` past the end.
fn u32_at(data: &[u8], at: usize, big_endian: bool) -> u32 {
    let Some(bytes) = data.get(at..at + 4).and_then(|slice| <[u8; 4]>::try_from(slice).ok()) else {
        return 0;
    };
    if big_endian { u32::from_be_bytes(bytes) } else { u32::from_le_bytes(bytes) }
}

fn uuid_in_thin_header(data: &[u8]) -> Option<String> {
    if u32_at(data, 0, false) != 0xFEED_FACF {
        return None;
    }
    let count = u32_at(data, 16, false);
    let mut cursor = 32usize; // sizeof(mach_header_64)
    for _ in 0..count {
        if cursor + 8 > data.len() {
            return None;
        }
        let command = u32_at(data, cursor, false);
        let size = u32_at(data, cursor + 4, false) as usize;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn own_identity_matches_itself() {
        let identity = current_process_start_identity().expect("identity");
        assert_eq!(evidence(std::process::id(), &identity), IdentityEvidence::Matching);
        assert_eq!(evidence(std::process::id(), "darwin:1:2:3"), IdentityEvidence::MismatchProven);
    }

    #[test]
    fn the_library_beside_the_executable_is_part_of_the_build() {
        let app = tempfile::tempdir().unwrap();
        let (programs, library) = (app.path().join("MacOS"), app.path().join("Frameworks/TrailKit.framework"));
        std::fs::create_dir_all(&programs).unwrap();
        std::fs::create_dir_all(&library).unwrap();
        let daemon = programs.join("traild");
        std::fs::write(&daemon, "daemon").unwrap();
        let alone = build_identity_of(&daemon).unwrap();

        std::fs::write(library.join("TrailKit"), "library").unwrap();

        let library = file_identity(&library.join("TrailKit")).unwrap();
        assert_eq!(build_identity_of(&daemon).unwrap(), format!("{alone}|{library}"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn test_binary_has_a_uuid() {
        let identity = current_build_identity().unwrap();
        assert!(identity.starts_with("uuid:") && identity.len() == 37, "{identity}");
    }
}
