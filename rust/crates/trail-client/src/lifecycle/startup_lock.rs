//! The lock that makes daemon startup single-flight across clients.

use std::path::Path;

use trail_host::lock::{self, HeldLock};
use trail_host::secure_fs;
use trail_logging::{Area, LogValue, Logger};

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "startup-lock");

/// Held until dropped.
#[derive(Debug)]
pub struct StartupLock {
    lock: HeldLock,
}

impl StartupLock {
    pub fn path(&self) -> &Path {
        self.lock.path()
    }

    /// `None` when another process holds it.
    pub fn try_acquire(path: &Path) -> TrailClientResult<Option<Self>> {
        let unavailable = |message: &str| TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, message);
        let refused = |message: &str, error: &trail_host::HostError| {
            LOG.debug("The startup lock was refused.", &[("cause", LogValue::private(error))]);
            unavailable(message)
        };
        let Some(directory) = path.parent() else {
            return Err(unavailable("The daemon startup lock could not be opened."));
        };
        secure_fs::create_private_directory(directory)
            .map_err(|error| refused("The daemon state directory permissions could not be secured.", &error))?;
        secure_fs::validate_private_directory(directory)
            .map_err(|error| refused("The daemon state directory is not a user-owned directory.", &error))?;
        if std::fs::symlink_metadata(path).is_ok_and(|metadata| !metadata.is_file()) {
            return Err(unavailable("The daemon startup lock is not a user-owned regular file."));
        }
        let held =
            lock::try_lock(path).map_err(|error| refused("The daemon startup lock could not be acquired.", &error))?;
        Ok(held.map(|lock| Self { lock }))
    }
}
