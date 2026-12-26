//! Small file operations the setup steps share.

use std::path::{Path, PathBuf};

use trail_logging::Logger;
pub(crate) use trail_setup_download::{is_out_of_space, remove_logged};

/// Best-effort cleanup of Trail's own scratch files and folders: a failure never changes the
/// outcome, but is always logged with its context.
pub(crate) fn remove_scratch(path: &Path, log: &Logger, reason: &'static str) {
    remove_logged(path, log, "Scratch file could not be removed", reason);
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
