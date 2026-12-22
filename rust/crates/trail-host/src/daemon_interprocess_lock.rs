//! The interprocess locks of the daemon's state: one start at a time (`startup.lock`) and one
//! daemon per data folder for its whole life (`daemon.lock`).
//!
//! An advisory `flock` on a file of this user's: the system releases it when the holder dies, so a
//! crashed daemon never leaves a lock behind.

use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use trail_logging::{Area, Logger};

use crate::DaemonInfrastructureResult;

#[cfg_attr(not(unix), allow(dead_code))]
static LOG: Logger = Logger::new(Area::Daemon, "interprocess-lock");

/// A held lock. It must be released with [`release`](Self::release) before it is dropped.
#[derive(Debug)]
pub struct DaemonInterprocessLock {
    lock_path: PathBuf,
    descriptor: Mutex<Option<File>>,
}

impl DaemonInterprocessLock {
    pub fn lock_path(&self) -> &Path {
        &self.lock_path
    }

    pub fn is_held(&self) -> bool {
        self.descriptor.lock().unwrap_or_else(PoisonError::into_inner).is_some()
    }

    /// Takes the lock at `lock_path` without waiting. Fails `LockAlreadyHeld` when another process
    /// holds it.
    pub fn acquire(lock_path: &Path) -> DaemonInfrastructureResult<Self> {
        let descriptor = platform::acquire(lock_path)?;
        Ok(Self { lock_path: lock_path.to_path_buf(), descriptor: Mutex::new(Some(descriptor)) })
    }

    /// Releases the lock; releasing a lock already released does nothing.
    pub fn release(&self) -> DaemonInfrastructureResult<()> {
        let held = self.descriptor.lock().unwrap_or_else(PoisonError::into_inner).take();
        match held {
            Some(descriptor) => platform::release(descriptor, &self.lock_path),
            None => Ok(()),
        }
    }
}

impl Drop for DaemonInterprocessLock {
    fn drop(&mut self) {
        if !std::thread::panicking() {
            debug_assert!(
                !self.is_held(),
                "DaemonInterprocessLock leaked without an explicit release(): {}",
                self.lock_path.display()
            );
        }
    }
}

#[cfg(unix)]
mod platform {
    use std::fs::{File, OpenOptions, Permissions, TryLockError};
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
    use std::path::Path;

    use super::LOG;
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult, DaemonSecureFile};
    use trail_logging::LogValue;

    fn text(path: &Path) -> String {
        path.to_string_lossy().into_owned()
    }

    pub(super) fn acquire(lock_path: &Path) -> DaemonInfrastructureResult<File> {
        DaemonSecureFile::prepare_directory(lock_path.parent().unwrap_or_else(|| Path::new("/")))?;
        let descriptor = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(DaemonSecureFile::USER_FILE_PERMISSIONS)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
            .open(lock_path)
            .map_err(|error| DaemonInfrastructureError::from_io("open_lock", text(lock_path), &error))?;
        let information = match descriptor.metadata() {
            Ok(information) => information,
            Err(error) => {
                close_best_effort(descriptor, lock_path, "fstat_lock_failed");
                return Err(DaemonInfrastructureError::from_io("fstat_lock", text(lock_path), &error));
            }
        };
        if !information.file_type().is_file() || information.uid() != crate::effective_user_id() {
            close_best_effort(descriptor, lock_path, "invalid_lock_file");
            return Err(DaemonInfrastructureError::invalid_state("lock_is_not_user_owned_regular_file"));
        }
        if let Err(error) = descriptor.set_permissions(Permissions::from_mode(DaemonSecureFile::USER_FILE_PERMISSIONS))
        {
            close_best_effort(descriptor, lock_path, "fchmod_lock_failed");
            return Err(DaemonInfrastructureError::from_io("fchmod_lock", text(lock_path), &error));
        }
        match descriptor.try_lock() {
            Ok(()) => Ok(descriptor),
            Err(TryLockError::WouldBlock) => {
                close_best_effort(descriptor, lock_path, "acquire_lock_failed");
                Err(DaemonInfrastructureError::LockAlreadyHeld { path: text(lock_path) })
            }
            Err(TryLockError::Error(error)) => {
                close_best_effort(descriptor, lock_path, "acquire_lock_failed");
                Err(DaemonInfrastructureError::from_io("acquire_lock", text(lock_path), &error))
            }
        }
    }

    pub(super) fn release(descriptor: File, lock_path: &Path) -> DaemonInfrastructureResult<()> {
        if let Err(error) = descriptor.unlock() {
            close_best_effort(descriptor, lock_path, "release_lock_failed");
            return Err(DaemonInfrastructureError::from_io("release_lock", text(lock_path), &error));
        }
        nix::unistd::close(descriptor)
            .map_err(|errno| DaemonInfrastructureError::io_failure("close_lock", text(lock_path), errno as i32))
    }

    fn close_best_effort(descriptor: File, path: &Path, context: &'static str) {
        if let Err(errno) = nix::unistd::close(descriptor) {
            LOG.debug(
                "Best-effort lock descriptor close failed.",
                &[
                    ("context", LogValue::private(context)),
                    ("path", LogValue::private(path.display())),
                    ("errno", LogValue::public(errno as i32)),
                ],
            );
        }
    }
}

#[cfg(not(unix))]
mod platform {
    use std::fs::File;
    use std::path::Path;

    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn acquire(_: &Path) -> DaemonInfrastructureResult<File> {
        Err(DaemonInfrastructureError::unsupported_platform("interprocess_lock"))
    }

    pub(super) fn release(_: File, _: &Path) -> DaemonInfrastructureResult<()> {
        Err(DaemonInfrastructureError::unsupported_platform("interprocess_unlock"))
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::DaemonInfrastructureError;

    #[test]
    fn a_second_holder_is_refused_until_the_first_releases() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("runtime/daemon.lock");
        let first = DaemonInterprocessLock::acquire(&path).unwrap();
        assert!(first.is_held());
        assert_eq!(
            DaemonInterprocessLock::acquire(&path).unwrap_err(),
            DaemonInfrastructureError::LockAlreadyHeld { path: path.to_string_lossy().into_owned() }
        );
        first.release().unwrap();
        assert!(!first.is_held());
        first.release().unwrap();
        let second = DaemonInterprocessLock::acquire(&path).unwrap();
        second.release().unwrap();
    }

    #[test]
    fn a_link_in_place_of_the_lock_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("elsewhere");
        std::fs::write(&target, b"").unwrap();
        let path = root.path().join("startup.lock");
        std::os::unix::fs::symlink(&target, &path).unwrap();
        let error = DaemonInterprocessLock::acquire(&path).unwrap_err();
        assert!(
            matches!(&error, DaemonInfrastructureError::IoFailure { operation, .. } if operation == "open_lock"),
            "{error:?}"
        );
    }
}
