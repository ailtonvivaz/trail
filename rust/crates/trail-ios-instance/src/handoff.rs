//! Media reaches the engine as one private file with a random name, just long enough to read it.
//! The engine never receives the caller's path.
use crate::{Inner, LOG};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_host::DaemonSecureFile;
use trail_instance::{cleanup_required, uncertain};
use trail_logging::LogValue;

const PREFIX: &str = "input-";

struct Stage(PathBuf);

impl Drop for Stage {
    fn drop(&mut self) {
        remove(&self.0);
    }
}

fn remove(file: &Path) {
    if let Err(error) = DaemonSecureFile::remove_if_present(file) {
        LOG.debug("Staged media cleanup deferred to the next start", &[("error", LogValue::private(&error))]);
    }
}

fn stage(directory: &Path, bytes: &[u8]) -> TrailResult<Stage> {
    // The engine refuses a path through a link.
    let directory = directory.canonicalize().map_err(|_| cleanup_required())?;
    let file = Stage(directory.join(format!("{PREFIX}{}", uuid::Uuid::new_v4().simple())));
    DaemonSecureFile::write_atomically(bytes, &file.0).map_err(|_| cleanup_required())?;
    Ok(file)
}

/// Removes what a daemon that ended abruptly left behind.
pub(crate) fn sweep(directory: &Path) {
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) => {
            LOG.debug("No staged media to clean", &[("errno", LogValue::public(error.raw_os_error()))]);
            return;
        }
    };
    let staged = |name: &str| name.trim_start_matches('.').strip_prefix(PREFIX).is_some_and(|rest| rest.len() >= 32);
    entries.flatten().filter(|entry| entry.file_name().to_str().is_some_and(staged)).for_each(|e| remove(&e.path()));
}

/// Sends `args` with the path of `bytes`. A caller that leaves never takes the file from the engine.
pub(crate) async fn send(
    inner: &Arc<Inner>,
    command: &'static str,
    mut args: Value,
    bytes: impl AsRef<[u8]> + Send + 'static,
) -> TrailResult<()> {
    let inner = inner.clone();
    tokio::spawn(async move {
        let directory = inner.lease.journal.directory()?.to_owned();
        let file = tokio::task::spawn_blocking(move || stage(&directory, bytes.as_ref()))
            .await
            .map_err(|_| cleanup_required())??;
        args["path"] = file.0.to_str().ok_or_else(cleanup_required)?.into();
        inner.mutate(command, args).await
    })
    .await
    .map_err(|_| uncertain())?
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn staged_media_is_private_leaves_after_use_and_never_takes_an_owner_record_along() {
        use std::os::unix::fs::PermissionsExt;
        let folder = tempfile::tempdir().unwrap();
        let owner = folder.path().join(format!("owner-{}.json", "a".repeat(32)));
        std::fs::write(&owner, "{}").unwrap();
        let file = stage(folder.path(), b"pixels").unwrap();
        let path = file.0.clone();
        assert_eq!(path.canonicalize().unwrap(), path);
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o600);
        drop(file);
        assert!(!path.exists());
        std::fs::write(&path, "left behind").unwrap();
        sweep(folder.path());
        assert!(!path.exists() && owner.exists());
    }
}
