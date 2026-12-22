//! What tells one file from another on this host without opening it: its volume and inode, its
//! kind, size and times, read without following a link.

use std::io;
use std::path::Path;
use std::time::SystemTime;

/// The identity of the entry at a path, as the file system records it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FileIdentity {
    /// The device the entry lives on (`st_dev`).
    pub volume: u64,
    pub inode: u64,
    pub is_directory: bool,
    pub is_file: bool,
    pub length: u64,
    /// When it was created, where the file system records it.
    pub created: Option<SystemTime>,
    /// When its metadata last changed (`st_ctime`), in seconds and nanoseconds.
    pub changed_seconds: i64,
    pub changed_nanoseconds: i64,
    pub modified: Option<SystemTime>,
}

/// The identity of the entry at `path`; a link is described, not followed. Fails `Unsupported` on
/// a host whose file system has no inodes to read.
pub fn file_identity(path: &Path) -> io::Result<FileIdentity> {
    platform::read(path)
}

#[cfg(unix)]
mod platform {
    use std::io;
    use std::os::unix::fs::MetadataExt;
    use std::path::Path;

    use super::FileIdentity;

    pub(super) fn read(path: &Path) -> io::Result<FileIdentity> {
        let metadata = std::fs::symlink_metadata(path)?;
        Ok(FileIdentity {
            volume: metadata.dev(),
            inode: metadata.ino(),
            is_directory: metadata.file_type().is_dir(),
            is_file: metadata.file_type().is_file(),
            length: metadata.len(),
            created: metadata.created().ok(),
            changed_seconds: metadata.ctime(),
            changed_nanoseconds: metadata.ctime_nsec(),
            modified: metadata.modified().ok(),
        })
    }
}

#[cfg(not(unix))]
mod platform {
    use std::io;
    use std::path::Path;

    use super::FileIdentity;

    pub(super) fn read(_: &Path) -> io::Result<FileIdentity> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "file identities are not available on this host"))
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn a_link_is_described_and_not_followed() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("model.usdz");
        std::fs::write(&file, b"abc").unwrap();
        let link = root.path().join("link");
        std::os::unix::fs::symlink(&file, &link).unwrap();
        let identity = file_identity(&file).unwrap();
        assert!(identity.is_file && !identity.is_directory);
        assert_eq!(identity.length, 3);
        let described = file_identity(&link).unwrap();
        assert!(!described.is_file);
        assert_ne!(described.inode, identity.inode);
        assert_eq!(described.volume, identity.volume);
        assert!(file_identity(root.path()).unwrap().is_directory);
    }
}
