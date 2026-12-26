//! Small file operations the setup steps share.

use std::path::{Path, PathBuf};

use trail_logging::{LogValue, Logger};

/// Whether the disk ran out of space.
pub(crate) fn is_out_of_space(error: &std::io::Error) -> bool {
    error.kind() == std::io::ErrorKind::StorageFull
}

/// Best-effort cleanup of Trail's own scratch files and folders: a failure never changes the
/// outcome, but is always logged with its context.
pub(crate) fn remove_scratch(path: &Path, log: &Logger, reason: &'static str) {
    remove_logged(path, log, "Scratch file could not be removed", reason);
}

/// [`remove_scratch`] under the caller's own log message.
pub(crate) fn remove_logged(path: &Path, log: &Logger, message: &'static str, reason: &'static str) {
    let removed = match std::fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => std::fs::remove_dir_all(path),
        Ok(_) => std::fs::remove_file(path),
        Err(error) => Err(error),
    };
    match removed {
        Ok(()) => {}
        // Nothing to remove.
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => log.debug(
            message,
            &[
                ("path", LogValue::private(path.display())),
                ("reason", LogValue::public(reason)),
                ("error", LogValue::error(&error)),
            ],
        ),
    }
}

/// Writes through a temporary file beside `path` and renames it over the target.
pub(crate) fn write_atomically(path: &Path, data: &[u8], log: &Logger) -> std::io::Result<()> {
    let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let temp: PathBuf = path.with_file_name(format!(".{name}.tmp-{}", uuid::Uuid::new_v4()));
    let result = std::fs::write(&temp, data).and_then(|()| std::fs::rename(&temp, path));
    if result.is_err() {
        remove_scratch(&temp, log, "temp file after a failed write");
    }
    result
}

/// The closest existing folder at or above `path`.
pub(crate) fn nearest_existing(path: &Path) -> PathBuf {
    path.ancestors().find(|candidate| candidate.exists()).unwrap_or(path).to_path_buf()
}
