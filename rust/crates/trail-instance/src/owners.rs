//! Each engine directory contains recovery records for its own targets. The
//! engine's private subdirectories and unrelated files never belong to a scan.
use std::path::{Path, PathBuf};
use trail_base::{DeviceId, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::cleanup_required;

static LOG: Logger = Logger::new(Area::Runtime, "app-instance-recovery");
const LEGACY: &str = "owner.json";

pub fn owner_file(directory: &Path, id: &DeviceId) -> TrailResult<PathBuf> {
    id.require_instance()?;
    Ok(directory.join(format!("owner-{}.json", id.native_identifier())))
}

fn owner(name: &str) -> Option<&str> {
    name.strip_prefix("owner-")?
        .strip_suffix(".json")
        .filter(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
}

/// Never use a renamed record as authority to dispose of a different target.
pub fn check_owner(path: &Path, id: &str) -> TrailResult<()> {
    match path.file_name().and_then(|n| n.to_str()) {
        Some(LEGACY) => Ok(()),
        Some(name) if owner(name) == Some(id) => Ok(()),
        _ => Err(cleanup_required()),
    }
}

pub async fn recover_owners<Fut: Future<Output = TrailResult<()>>>(
    directory: &Path,
    mut recover: impl FnMut(PathBuf) -> Fut,
) -> TrailResult<()> {
    match directory.symlink_metadata() {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Ok(meta) if meta.is_dir() => {}
        _ => return Err(cleanup_required()),
    }
    let mut result = Ok(());
    for item in std::fs::read_dir(directory).map_err(|_| cleanup_required())? {
        let entry = match item {
            Ok(entry) => entry,
            Err(error) => {
                LOG.debug("Owner record unavailable", &[("errno", LogValue::public(error.raw_os_error()))]);
                result = Err(cleanup_required());
                continue;
            }
        };
        if !entry.file_name().to_str().is_some_and(|name| name == LEGACY || owner(name).is_some()) {
            continue;
        }
        // A corrupt record or failed supervisor must not strand a healthy sibling.
        if let Err(error) = recover(entry.path()).await {
            LOG.debug("Could not recover an app instance", &[("error.code", LogValue::public(error.code))]);
            result = Err(error);
        }
    }
    result
}
