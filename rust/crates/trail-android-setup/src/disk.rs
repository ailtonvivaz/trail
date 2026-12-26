//! Free space on the volume a folder lives on.

use std::path::Path;

use sysinfo::Disks;
use trail_logging::{Area, Logger};

use crate::files::nearest_existing;

static LOG: Logger = Logger::new(Area::Android, "setup.detector");

/// The space available on the volume `path` lives on (its nearest existing parent). On macOS this
/// counts purgeable space, as the system reports it for important usage.
pub fn system_free_disk_bytes(path: &Path) -> Option<i64> {
    let probe = nearest_existing(path);
    let resolved = trail_host::paths::canonicalize(&probe)
        .inspect_err(|error| {
            LOG.debug("Volume path not resolved", &[("error", trail_logging::LogValue::error(error))]);
        })
        .ok();
    let disks = Disks::new_with_refreshed_list();
    let volume_of = |path: &Path| {
        disks
            .list()
            .iter()
            .filter(|disk| path.starts_with(disk.mount_point()))
            .max_by_key(|disk| disk.mount_point().components().count())
    };
    let disk = resolved.as_deref().and_then(volume_of).or_else(|| volume_of(&probe));
    let free = disk.and_then(|disk| i64::try_from(disk.available_space()).ok());
    if free.is_none() {
        LOG.debug("Free disk space unreadable", &[]);
    }
    free
}
