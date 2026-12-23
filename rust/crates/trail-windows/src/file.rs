//! What tells one file from another on a volume.
#![allow(unsafe_code)]

use std::fs::File;
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::Path;

use windows_sys::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, FILE_BASIC_INFO, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_READ_ATTRIBUTES, FileBasicInfo, GetFileInformationByHandle, GetFileInformationByHandleEx,
};

/// The identity of an entry on its volume.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct EntryIdentity {
    pub volume: u64,
    pub index: u64,
    /// When its metadata last changed, in 100 ns intervals since 1601-01-01.
    pub changed: i64,
}

/// Reads the identity of the entry at `path`; a link is described, not followed.
pub fn entry_identity(path: &Path) -> io::Result<EntryIdentity> {
    let entry = File::options()
        .access_mode(FILE_READ_ATTRIBUTES)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?;
    open_entry_identity(&entry)
}

/// Reads the identity of an open entry.
pub fn open_entry_identity(entry: &File) -> io::Result<EntryIdentity> {
    // SAFETY: both structures are plain integers, for which zero is a value.
    let (mut identity, mut basic): (BY_HANDLE_FILE_INFORMATION, FILE_BASIC_INFO) = unsafe { (zeroed(), zeroed()) };
    // SAFETY: the handle is open through the call and the structure is written in place.
    if unsafe { GetFileInformationByHandle(entry.as_raw_handle(), &mut identity) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: as above, and the size is that of the structure `FileBasicInfo` fills.
    let read = unsafe {
        GetFileInformationByHandleEx(
            entry.as_raw_handle(),
            FileBasicInfo,
            (&raw mut basic).cast(),
            size_of::<FILE_BASIC_INFO>() as u32,
        )
    };
    if read == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(EntryIdentity {
        volume: u64::from(identity.dwVolumeSerialNumber),
        index: u64::from(identity.nFileIndexHigh) << 32 | u64::from(identity.nFileIndexLow),
        changed: basic.ChangeTime,
    })
}
