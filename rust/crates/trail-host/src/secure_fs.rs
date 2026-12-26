//! Protected state files: the daemon registry and its credential.
//!
//! Only the user who runs the daemon may read them. On Unix that is a directory with mode 0700
//! and files with mode 0600 owned by the effective user, read without following links. A client
//! refuses a state file with looser permissions, so a token another user could read is never
//! used. Writes go to a temporary file in the same directory and are renamed into place, so a
//! reader sees either the old or the new content, never a partial one.
//!
//! On Windows the access list says the same: only this user, the system and the administrators,
//! wherever the data folder is.

use crate::{HostError, Result};
use std::io::{Read, Write};
use std::path::Path;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "secure-file");

/// The largest protected state file a reader accepts.
pub const MAXIMUM_STATE_FILE_BYTES: u64 = 64 * 1024;

/// Creates `path` and its parents, and makes `path` itself private to the user.
pub fn create_private_directory(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path).map_err(|e| HostError::io("create directory", path, e))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| HostError::io("restrict directory", path, e))?;
    }
    #[cfg(windows)]
    crate::windows_files::make_directory_private(path).map_err(|e| HostError::io("restrict directory", path, e))?;
    Ok(())
}

/// Creates `path` private to the user in a place other users may write to, such as `/tmp`, and
/// refuses it, or its parent, when it is not a real directory that this user owns and nobody else
/// can write to: another user could create either one first and swap what is inside for a link.
#[cfg(unix)]
pub fn create_directory_in_shared_place(path: &Path) -> Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt};
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .map_err(|e| HostError::io("create directory", path, e))?;
    for directory in path.parent().into_iter().chain([path]) {
        let metadata =
            std::fs::symlink_metadata(directory).map_err(|e| HostError::io("inspect directory", directory, e))?;
        let refusal = if !metadata.is_dir() {
            "is not a directory"
        } else if metadata.uid() != crate::effective_user_id() {
            "belongs to another user"
        } else if metadata.mode() & 0o022 != 0 {
            "can be written by other users"
        } else {
            continue;
        };
        return Err(HostError::Unsafe(format!("{} {refusal}", directory.display())));
    }
    Ok(())
}

/// Closes a folder of this user that others can enter only because the folder above it was opened,
/// which happens to one that has no rules of its own yet. A folder opened by itself is left as it
/// is, for [`validate_private_directory`] to refuse. Only Windows folders follow the one above.
pub fn close_if_opened_from_above(path: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        let protection =
            crate::windows_files::protection_of(path).map_err(|e| HostError::io("inspect directory", path, e))?;
        if protection.owned_by_user && !protection.user_only && protection.inherits {
            crate::windows_files::make_directory_private(path)
                .map_err(|e| HostError::io("restrict directory", path, e))?;
            LOG.info(
                "A folder opened by the one above it is private again",
                &[("path", LogValue::private(path.display()))],
            );
        }
    }
    #[cfg(not(windows))]
    let _ = path;
    Ok(())
}

/// Checks that `path` is a directory owned by this user that nobody else can enter.
pub fn validate_private_directory(path: &Path) -> Result<()> {
    let metadata = std::fs::symlink_metadata(path).map_err(|e| HostError::io("inspect directory", path, e))?;
    if !metadata.is_dir() {
        return Err(HostError::Unsafe(format!("{} is not a directory", path.display())));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.uid() != crate::effective_user_id() || metadata.mode() & 0o077 != 0 {
            return Err(HostError::Unsafe(format!("{} has unsafe ownership or permissions", path.display())));
        }
    }
    #[cfg(windows)]
    {
        let protection =
            crate::windows_files::protection_of(path).map_err(|e| HostError::io("inspect directory", path, e))?;
        if !protection.owned_by_user || !protection.user_only {
            return Err(HostError::Unsafe(format!("{} has unsafe ownership or permissions", path.display())));
        }
    }
    Ok(())
}

/// Writes `contents` to `path` atomically, readable only by this user.
pub fn write_private_file(path: &Path, contents: &[u8]) -> Result<()> {
    let directory = path.parent().ok_or_else(|| HostError::Unsafe(format!("{} has no parent", path.display())))?;
    let file_name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let mut suffix = [0u8; 8];
    getrandom::fill(&mut suffix).map_err(|e| HostError::Unsafe(format!("random suffix: {e}")))?;
    let temporary = directory.join(format!(".{file_name}.{}.tmp", crate::token::hex(&suffix)));
    let result = (|| {
        let mut file =
            create_private_file(&temporary).map_err(|e| HostError::io("create state file", &temporary, e))?;
        file.write_all(contents).map_err(|e| HostError::io("write state file", &temporary, e))?;
        file.sync_all().map_err(|e| HostError::io("sync state file", &temporary, e))?;
        // Windows does not rename a file this process still has open.
        drop(file);
        crate::replace_file(&temporary, path).map_err(|e| HostError::io("publish state file", path, e))
    })();
    if result.is_err()
        && let Err(error) = std::fs::remove_file(&temporary)
        && error.kind() != std::io::ErrorKind::NotFound
    {
        LOG.debug(
            "Temporary state file was not removed after a failed write",
            &[("path", LogValue::private(temporary.display())), ("error", LogValue::error(&error))],
        );
    }
    result?;
    sync_directory(directory)
}

#[cfg(unix)]
fn create_private_file(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true).mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    options.open(path)
}

#[cfg(windows)]
fn create_private_file(path: &Path) -> std::io::Result<std::fs::File> {
    trail_windows::create_private_file(path)
}

/// Flushes `directory` itself, so a rename or removal inside it survives a crash. On Windows the
/// file system's journal does that.
fn sync_directory(directory: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        let folder = std::fs::File::open(directory).map_err(|e| HostError::io("open state directory", directory, e))?;
        nix::unistd::fsync(&folder)
            .map_err(|errno| HostError::io("sync state directory", directory, std::io::Error::from(errno)))?;
    }
    #[cfg(not(unix))]
    let _ = directory;
    Ok(())
}

/// Reads a protected state file, refusing links, foreign owners, loose permissions and files
/// larger than [`MAXIMUM_STATE_FILE_BYTES`].
pub fn read_private_file(path: &Path) -> Result<Vec<u8>> {
    let file = open_for_reading(path).map_err(|e| HostError::io("open state file", path, e))?;
    let metadata = file.metadata().map_err(|e| HostError::io("inspect state file", path, e))?;
    if !metadata.is_file() || metadata.len() > MAXIMUM_STATE_FILE_BYTES {
        return Err(HostError::Unsafe(format!("{} is not a small regular file", path.display())));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.uid() != crate::effective_user_id() || metadata.mode() & 0o077 != 0 {
            return Err(HostError::Unsafe(format!("{} has unsafe ownership or permissions", path.display())));
        }
    }
    #[cfg(windows)]
    {
        let protection = trail_windows::protection(&file).map_err(|e| HostError::io("inspect state file", path, e))?;
        if !protection.owned_by_user || !protection.user_only {
            return Err(HostError::Unsafe(format!("{} has unsafe ownership or permissions", path.display())));
        }
    }
    let mut contents = Vec::with_capacity(metadata.len() as usize);
    file.take(MAXIMUM_STATE_FILE_BYTES + 1)
        .read_to_end(&mut contents)
        .map_err(|e| HostError::io("read state file", path, e))?;
    if contents.len() as u64 > MAXIMUM_STATE_FILE_BYTES {
        return Err(HostError::Unsafe(format!("{} grew past the size limit", path.display())));
    }
    Ok(contents)
}

#[cfg(unix)]
fn open_for_reading(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(path)
}

#[cfg(windows)]
fn open_for_reading(path: &Path) -> std::io::Result<std::fs::File> {
    crate::windows_files::open_for_reading(path)
}

/// Removes `path`; a file that is already gone is not an error.
pub fn remove_if_present(path: &Path) -> Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(HostError::io("remove state file", path, error)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_is_private() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = dir.path().join("runtime");
        create_private_directory(&runtime).unwrap();
        validate_private_directory(&runtime).unwrap();
        let file = runtime.join("registry-v1.json");
        write_private_file(&file, b"{}").unwrap();
        assert_eq!(read_private_file(&file).unwrap(), b"{}");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(std::fs::metadata(&runtime).unwrap().permissions().mode() & 0o777, 0o700);
        }
    }

    #[cfg(unix)]
    #[test]
    fn loose_permissions_are_refused() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("token");
        std::fs::write(&file, b"x").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(read_private_file(&file).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn links_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("target");
        write_private_file(&target, b"x").unwrap();
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(read_private_file(&link).is_err());
    }
}
