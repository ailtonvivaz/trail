//! What a setup does with the files it keeps for itself.

use std::path::Path;

use trail_logging::{LogValue, Logger};

/// Whether the disk ran out of space.
pub fn is_out_of_space(error: &std::io::Error) -> bool {
    error.kind() == std::io::ErrorKind::StorageFull
}

/// Best-effort removal of Trail's own scratch file or folder, under the caller's log message: a
/// failure never changes the outcome, but is always logged with its context.
pub fn remove_logged(path: &Path, log: &Logger, message: &'static str, reason: &'static str) {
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
