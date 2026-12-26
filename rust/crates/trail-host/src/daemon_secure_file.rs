//! The daemon's protected state files: its registry, its credentials and their folder.
//!
//! Only the user who runs the daemon may read them: the folder is `0700`, the files `0600`, both
//! owned by the effective user, and files are read without following a link. A write goes to a new
//! temporary file in the same folder, is flushed and renamed into place and the folder is flushed
//! after it, so a reader sees the old content or the new one, never a part.
//!
//! On Windows the access list says what the owner and the mode say on Unix, and the file system's
//! journal keeps a rename: there is no folder to flush.

use std::path::Path;

use trail_logging::{Area, Logger};

use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

static LOG: Logger = Logger::new(Area::Daemon, "secure-file");

/// What an ownership check concerns, which names the reason it is refused with.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum OwnedResource {
    Directory,
    File,
}

impl OwnedResource {
    pub fn rejection_reason(self) -> &'static str {
        match self {
            Self::Directory => "state_directory_has_different_owner",
            Self::File => "state_file_has_different_owner",
        }
    }
}

/// The protected file operations of the daemon's state.
pub struct DaemonSecureFile;

impl DaemonSecureFile {
    pub const USER_FILE_PERMISSIONS: u32 = 0o600;
    pub const USER_DIRECTORY_PERMISSIONS: u32 = 0o700;

    /// Creates `directory` and its parents and checks it is a folder of this user that nobody else
    /// can enter, tightening its mode to `0700`.
    pub fn prepare_directory(directory: &Path) -> DaemonInfrastructureResult<()> {
        platform::prepare_directory(directory)
    }

    /// Replaces `destination` with `data`, readable only by this user.
    pub fn write_atomically(data: &[u8], destination: &Path) -> DaemonInfrastructureResult<()> {
        platform::write_atomically(data, destination)
    }

    /// Reads a file of this user's that nobody else can read, refusing a link, another owner, a
    /// looser mode and more than `maximum_byte_count` bytes.
    pub fn read_user_only(source: &Path, maximum_byte_count: usize) -> DaemonInfrastructureResult<Vec<u8>> {
        if maximum_byte_count == 0 {
            return Err(DaemonInfrastructureError::invalid_state("maximum_byte_count_must_be_positive"));
        }
        platform::read_user_only(source, maximum_byte_count)
    }

    pub fn validate_ownership(
        observed_user_id: u32,
        effective_user_id: u32,
        resource: OwnedResource,
    ) -> DaemonInfrastructureResult<()> {
        if observed_user_id != effective_user_id {
            return Err(DaemonInfrastructureError::invalid_state(resource.rejection_reason()));
        }
        Ok(())
    }

    /// Removes `file` and flushes its folder; a file that is already gone is not an error.
    pub fn remove_if_present(file: &Path) -> DaemonInfrastructureResult<()> {
        platform::remove_if_present(file)
    }
}

fn path_text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

#[cfg(unix)]
mod platform {
    use std::fs::{DirBuilder, File, OpenOptions, Permissions};
    use std::io::{ErrorKind, Read, Write};
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
    use std::path::Path;

    use super::{DaemonSecureFile, LOG, OwnedResource, path_text};
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};
    use trail_logging::LogValue;

    fn io_error(operation: &str, path: &Path, error: &std::io::Error) -> DaemonInfrastructureError {
        DaemonInfrastructureError::from_io(operation, path_text(path), error)
    }

    fn errno_error(operation: &str, path: &Path, errno: nix::errno::Errno) -> DaemonInfrastructureError {
        DaemonInfrastructureError::io_failure(operation, path_text(path), errno as i32)
    }

    pub(super) fn effective_user_id() -> u32 {
        nix::unistd::geteuid().as_raw()
    }

    pub(super) fn prepare_directory(directory: &Path) -> DaemonInfrastructureResult<()> {
        DirBuilder::new()
            .recursive(true)
            .mode(DaemonSecureFile::USER_DIRECTORY_PERMISSIONS)
            .create(directory)
            .map_err(|error| io_error("create_directory", directory, &error))?;
        let information =
            std::fs::symlink_metadata(directory).map_err(|error| io_error("lstat_directory", directory, &error))?;
        if !information.file_type().is_dir() {
            return Err(DaemonInfrastructureError::invalid_state("state_directory_is_not_a_directory"));
        }
        DaemonSecureFile::validate_ownership(information.uid(), effective_user_id(), OwnedResource::Directory)?;
        std::fs::set_permissions(directory, Permissions::from_mode(DaemonSecureFile::USER_DIRECTORY_PERMISSIONS))
            .map_err(|error| io_error("chmod_directory", directory, &error))
    }

    pub(super) fn write_atomically(data: &[u8], destination: &Path) -> DaemonInfrastructureResult<()> {
        let directory = destination.parent().unwrap_or_else(|| Path::new("/"));
        prepare_directory(directory)?;
        let name = destination.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        let temporary = directory.join(format!(".{name}.{}.tmp", uuid::Uuid::new_v4().to_string().to_uppercase()));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(DaemonSecureFile::USER_FILE_PERMISSIONS)
            .custom_flags(libc::O_CLOEXEC)
            .open(&temporary)
            .map_err(|error| io_error("open_temporary", &temporary, &error))?;
        let mut open = Some(file);
        let written = write_and_close(&mut open, data, &temporary);
        if let Err(error) = written {
            if let Some(file) = open.take() {
                close_best_effort(file, &temporary, "cleanup_failed_temporary_write");
            }
            unlink_best_effort(&temporary, "cleanup_failed_temporary_write");
            return Err(error);
        }
        if let Err(error) = std::fs::rename(&temporary, destination) {
            let failure = io_error("rename_temporary", destination, &error);
            unlink_best_effort(&temporary, "cleanup_failed_rename");
            return Err(failure);
        }
        sync_directory(directory)
    }

    /// Writes, flushes and closes the temporary file; `open` is emptied once the file is closed.
    fn write_and_close(open: &mut Option<File>, data: &[u8], path: &Path) -> DaemonInfrastructureResult<()> {
        let Some(file) = open.as_mut() else { return Ok(()) };
        if let Err(error) = file.write_all(data) {
            return Err(if error.kind() == ErrorKind::WriteZero {
                DaemonInfrastructureError::invalid_state("zero_length_state_write")
            } else {
                io_error("write_temporary", path, &error)
            });
        }
        file.set_permissions(Permissions::from_mode(DaemonSecureFile::USER_FILE_PERMISSIONS))
            .map_err(|error| io_error("fchmod_temporary", path, &error))?;
        nix::unistd::fsync(&*file).map_err(|errno| errno_error("fsync_temporary", path, errno))?;
        if let Some(file) = open.take() {
            nix::unistd::close(file).map_err(|errno| errno_error("close_temporary", path, errno))?;
        }
        Ok(())
    }

    pub(super) fn read_user_only(path: &Path, maximum_byte_count: usize) -> DaemonInfrastructureResult<Vec<u8>> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
            .open(path)
            .map_err(|error| io_error("open_user_file", path, &error))?;
        let mut open = Some(file);
        let result = read_and_close(&mut open, path, maximum_byte_count);
        if result.is_err()
            && let Some(file) = open.take()
        {
            close_best_effort(file, path, "cleanup_failed_user_file_read");
        }
        result
    }

    fn read_and_close(
        open: &mut Option<File>,
        path: &Path,
        maximum_byte_count: usize,
    ) -> DaemonInfrastructureResult<Vec<u8>> {
        let Some(file) = open.as_mut() else { return Ok(Vec::new()) };
        let information = file.metadata().map_err(|error| io_error("fstat_user_file", path, &error))?;
        if !information.file_type().is_file() {
            return Err(DaemonInfrastructureError::invalid_state("state_file_is_not_regular"));
        }
        DaemonSecureFile::validate_ownership(information.uid(), effective_user_id(), OwnedResource::File)?;
        if information.mode() & 0o077 != 0 {
            return Err(DaemonInfrastructureError::invalid_state("state_file_is_not_user_only"));
        }
        if information.size() > maximum_byte_count as u64 {
            return Err(DaemonInfrastructureError::invalid_state("state_file_exceeds_size_limit"));
        }
        let mut result = Vec::with_capacity(information.size() as usize);
        let mut buffer = [0u8; 4_096];
        loop {
            let count = match file.read(&mut buffer) {
                Ok(count) => count,
                Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                Err(error) => return Err(io_error("read_user_file", path, &error)),
            };
            if count == 0 {
                break;
            }
            if result.len() + count > maximum_byte_count {
                return Err(DaemonInfrastructureError::invalid_state("state_file_exceeds_size_limit"));
            }
            result.extend_from_slice(&buffer[..count]);
        }
        if let Some(file) = open.take() {
            nix::unistd::close(file).map_err(|errno| errno_error("close_user_file", path, errno))?;
        }
        Ok(result)
    }

    pub(super) fn remove_if_present(file: &Path) -> DaemonInfrastructureResult<()> {
        match std::fs::remove_file(file) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(io_error("unlink_state_file", file, &error)),
        }
        sync_directory(file.parent().unwrap_or_else(|| Path::new("/")))
    }

    pub(super) fn sync_directory(directory: &Path) -> DaemonInfrastructureResult<()> {
        let descriptor = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_CLOEXEC)
            .open(directory)
            .map_err(|error| io_error("open_parent_directory", directory, &error))?;
        if let Err(errno) = nix::unistd::fsync(&descriptor) {
            let failure = errno_error("fsync_parent_directory", directory, errno);
            close_best_effort(descriptor, directory, "cleanup_failed_directory_fsync");
            return Err(failure);
        }
        nix::unistd::close(descriptor).map_err(|errno| errno_error("close_parent_directory", directory, errno))
    }

    fn close_best_effort(file: File, path: &Path, context: &'static str) {
        if let Err(errno) = nix::unistd::close(file) {
            LOG.debug(
                "Best-effort close failed.",
                &[
                    ("context", LogValue::private(context)),
                    ("path", LogValue::private(path.display())),
                    ("errno", LogValue::public(errno as i32)),
                ],
            );
        }
    }

    fn unlink_best_effort(path: &Path, context: &'static str) {
        match std::fs::remove_file(path) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => LOG.debug(
                "Best-effort unlink failed.",
                &[
                    ("context", LogValue::private(context)),
                    ("path", LogValue::private(path.display())),
                    ("errno", LogValue::public(error.raw_os_error().unwrap_or(0))),
                ],
            ),
        }
    }
}

#[cfg(windows)]
mod platform {
    use std::io::{ErrorKind, Read, Write};
    use std::path::Path;

    use super::{LOG, OwnedResource, path_text};
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult, windows_files};
    use trail_logging::LogValue;

    fn io_error(operation: &str, path: &Path, error: &std::io::Error) -> DaemonInfrastructureError {
        DaemonInfrastructureError::from_io(operation, path_text(path), error)
    }

    pub(super) fn prepare_directory(directory: &Path) -> DaemonInfrastructureResult<()> {
        std::fs::create_dir_all(directory).map_err(|error| io_error("create_directory", directory, &error))?;
        let information =
            std::fs::symlink_metadata(directory).map_err(|error| io_error("lstat_directory", directory, &error))?;
        if !information.is_dir() {
            return Err(DaemonInfrastructureError::invalid_state("state_directory_is_not_a_directory"));
        }
        let protection =
            windows_files::protection_of(directory).map_err(|error| io_error("lstat_directory", directory, &error))?;
        if !protection.owned_by_user {
            return Err(DaemonInfrastructureError::invalid_state(OwnedResource::Directory.rejection_reason()));
        }
        windows_files::make_directory_private(directory).map_err(|error| io_error("chmod_directory", directory, &error))
    }

    pub(super) fn write_atomically(data: &[u8], destination: &Path) -> DaemonInfrastructureResult<()> {
        let directory = destination.parent().unwrap_or_else(|| Path::new("."));
        prepare_directory(directory)?;
        let name = destination.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        let temporary = directory.join(format!(".{name}.{}.tmp", uuid::Uuid::new_v4().to_string().to_uppercase()));
        let written = write_new(data, &temporary).and_then(|()| {
            std::fs::rename(&temporary, destination).map_err(|error| io_error("rename_temporary", destination, &error))
        });
        if written.is_err()
            && let Err(error) = std::fs::remove_file(&temporary)
            && error.kind() != ErrorKind::NotFound
        {
            LOG.debug(
                "Best-effort unlink failed.",
                &[("path", LogValue::private(temporary.display())), ("error", LogValue::error(&error))],
            );
        }
        written
    }

    /// Creates `path` with `data`, flushed and closed: a file still open here could not be renamed.
    fn write_new(data: &[u8], path: &Path) -> DaemonInfrastructureResult<()> {
        let mut file =
            trail_windows::create_private_file(path).map_err(|error| io_error("open_temporary", path, &error))?;
        file.write_all(data).map_err(|error| io_error("write_temporary", path, &error))?;
        file.sync_all().map_err(|error| io_error("fsync_temporary", path, &error))
    }

    pub(super) fn read_user_only(path: &Path, maximum_byte_count: usize) -> DaemonInfrastructureResult<Vec<u8>> {
        let file = windows_files::open_for_reading(path).map_err(|error| io_error("open_user_file", path, &error))?;
        let information = file.metadata().map_err(|error| io_error("fstat_user_file", path, &error))?;
        if !information.is_file() {
            return Err(DaemonInfrastructureError::invalid_state("state_file_is_not_regular"));
        }
        let protection = trail_windows::protection(&file).map_err(|error| io_error("fstat_user_file", path, &error))?;
        if !protection.owned_by_user {
            return Err(DaemonInfrastructureError::invalid_state(OwnedResource::File.rejection_reason()));
        }
        if !protection.user_only {
            return Err(DaemonInfrastructureError::invalid_state("state_file_is_not_user_only"));
        }
        let mut contents = Vec::new();
        file.take(maximum_byte_count as u64 + 1)
            .read_to_end(&mut contents)
            .map_err(|error| io_error("read_user_file", path, &error))?;
        if contents.len() > maximum_byte_count {
            return Err(DaemonInfrastructureError::invalid_state("state_file_exceeds_size_limit"));
        }
        Ok(contents)
    }

    pub(super) fn remove_if_present(file: &Path) -> DaemonInfrastructureResult<()> {
        match std::fs::remove_file(file) {
            Err(error) if error.kind() != ErrorKind::NotFound => Err(io_error("unlink_state_file", file, &error)),
            _ => Ok(()),
        }
    }
}

/// The effective user of this process, which owns every protected file it accepts.
#[cfg(unix)]
pub fn effective_user_id() -> u32 {
    platform::effective_user_id()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;

    #[cfg(unix)]
    fn mode(path: &Path) -> u32 {
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    #[cfg(unix)]
    #[test]
    fn an_atomic_write_leaves_a_user_only_file_in_a_user_only_folder() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("runtime/registry-v1.json");
        DaemonSecureFile::write_atomically(b"{}", &file).unwrap();
        assert_eq!(DaemonSecureFile::read_user_only(&file, 64).unwrap(), b"{}");
        assert_eq!(mode(&file), 0o600);
        assert_eq!(mode(&root.path().join("runtime")), 0o700);
        let leftovers: Vec<_> = std::fs::read_dir(root.path().join("runtime"))
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(leftovers, vec!["registry-v1.json".to_owned()]);
    }

    #[cfg(unix)]
    #[test]
    fn a_loose_folder_is_tightened() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("runtime");
        std::fs::create_dir(&folder).unwrap();
        std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o755)).unwrap();
        DaemonSecureFile::prepare_directory(&folder).unwrap();
        assert_eq!(mode(&folder), 0o700);
    }

    #[test]
    fn a_file_in_place_of_the_folder_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("runtime");
        std::fs::write(&folder, b"x").unwrap();
        assert!(DaemonSecureFile::prepare_directory(&folder).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn a_link_in_place_of_the_folder_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        std::fs::create_dir(&target).unwrap();
        let link = root.path().join("runtime");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert_eq!(
            DaemonSecureFile::prepare_directory(&link),
            Err(DaemonInfrastructureError::invalid_state("state_directory_is_not_a_directory"))
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_readable_file_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("token");
        std::fs::write(&file, b"x").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            DaemonSecureFile::read_user_only(&file, 64),
            Err(DaemonInfrastructureError::invalid_state("state_file_is_not_user_only"))
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_not_followed() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        DaemonSecureFile::write_atomically(b"x", &target).unwrap();
        let link = root.path().join("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let error = DaemonSecureFile::read_user_only(&link, 64).unwrap_err();
        assert!(
            matches!(&error, DaemonInfrastructureError::IoFailure { operation, .. } if operation == "open_user_file"),
            "{error:?}"
        );
    }

    #[test]
    fn a_file_past_the_limit_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("big");
        DaemonSecureFile::write_atomically(&[b'a'; 65], &file).unwrap();
        assert_eq!(
            DaemonSecureFile::read_user_only(&file, 64),
            Err(DaemonInfrastructureError::invalid_state("state_file_exceeds_size_limit"))
        );
        assert_eq!(
            DaemonSecureFile::read_user_only(&file, 0),
            Err(DaemonInfrastructureError::invalid_state("maximum_byte_count_must_be_positive"))
        );
    }

    #[test]
    fn a_directory_is_not_a_regular_file() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("folder");
        std::fs::create_dir(&folder).unwrap();
        assert!(DaemonSecureFile::read_user_only(&folder, 64).is_err());
    }

    #[test]
    fn removing_twice_is_not_an_error() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("token");
        DaemonSecureFile::write_atomically(b"x", &file).unwrap();
        DaemonSecureFile::remove_if_present(&file).unwrap();
        DaemonSecureFile::remove_if_present(&file).unwrap();
        assert!(!file.exists());
    }

    #[cfg(windows)]
    #[test]
    fn what_others_can_open_is_tightened_or_refused() {
        let open_to_everyone = |path: &Path| {
            let granted = std::process::Command::new("icacls").arg(path).args(["/grant", "*S-1-1-0:R"]).output();
            assert!(granted.unwrap().status.success());
        };
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("runtime");
        std::fs::create_dir(&folder).unwrap();
        open_to_everyone(&folder);
        let file = folder.join("registry-v1.json");
        DaemonSecureFile::write_atomically(b"{}", &file).unwrap();
        DaemonSecureFile::write_atomically(b"[]", &file).unwrap();
        assert_eq!(DaemonSecureFile::read_user_only(&file, 64).unwrap(), b"[]");
        assert!(crate::windows_files::protection_of(&folder).unwrap().user_only);
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1, "a temporary file was left behind");
        open_to_everyone(&file);
        assert_eq!(
            DaemonSecureFile::read_user_only(&file, 64),
            Err(DaemonInfrastructureError::invalid_state("state_file_is_not_user_only"))
        );
    }

    #[test]
    fn ownership_is_checked_against_the_effective_user() {
        assert_eq!(
            DaemonSecureFile::validate_ownership(501, 502, OwnedResource::Directory),
            Err(DaemonInfrastructureError::invalid_state("state_directory_has_different_owner"))
        );
        assert_eq!(
            DaemonSecureFile::validate_ownership(501, 502, OwnedResource::File),
            Err(DaemonInfrastructureError::invalid_state("state_file_has_different_owner"))
        );
        assert_eq!(DaemonSecureFile::validate_ownership(501, 501, OwnedResource::File), Ok(()));
    }
}
