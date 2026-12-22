//! The interprocess lock that makes daemon startup single-flight.
//!
//! Uses the standard library's advisory file lock (`flock` on Unix, `LockFileEx` on Windows), so
//! the lock is released by the operating system when the holder dies, even without cleanup.

use crate::{HostError, Result};
use std::fs::{File, OpenOptions};
use std::path::{Path, PathBuf};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "interprocess-lock");

/// A held exclusive lock; dropping it releases the lock.
#[derive(Debug)]
pub struct HeldLock {
    file: File,
    path: PathBuf,
}

impl HeldLock {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for HeldLock {
    fn drop(&mut self) {
        if let Err(error) = self.file.unlock() {
            LOG.debug(
                "Lock release failed; the system releases it when the file closes",
                &[("path", LogValue::private(self.path.display())), ("error", LogValue::error(&error))],
            );
        }
    }
}

fn open(path: &Path) -> Result<File> {
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path).map_err(|e| HostError::io("open lock", path, e))
}

/// Takes the lock without waiting; `None` when another process holds it.
pub fn try_lock(path: &Path) -> Result<Option<HeldLock>> {
    let file = open(path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(HeldLock { file, path: path.to_path_buf() })),
        Err(std::fs::TryLockError::WouldBlock) => Ok(None),
        Err(std::fs::TryLockError::Error(e)) => Err(HostError::io("lock", path, e)),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn second_holder_is_refused_until_release() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("startup.lock");
        let first = super::try_lock(&path).unwrap().expect("first");
        // Same process, different open file description: flock treats it as a separate holder.
        assert!(super::try_lock(&path).unwrap().is_none());
        drop(first);
        assert!(super::try_lock(&path).unwrap().is_some());
    }
}
