//! Small file operations of the hook state.

use std::io::{self, ErrorKind};
use std::path::Path;

/// Writes through a sibling file and a rename, so a reader never sees half a record.
pub(crate) fn write_atomically(path: &Path, data: &[u8]) -> io::Result<()> {
    let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let staging = path.with_file_name(format!(".{name}.{}", uuid::Uuid::new_v4()));
    let written = std::fs::write(&staging, data).and_then(|()| std::fs::rename(&staging, path));
    if written.is_err()
        && let Err(error) = remove_if_present(&staging)
    {
        crate::LOG.debug("Could not remove a staged hook file", &[("cause", trail_logging::LogValue::error(&error))]);
    }
    written
}

pub(crate) fn read_if_present(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match std::fs::read(path) {
        Ok(data) => Ok(Some(data)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

pub(crate) fn remove_if_present(path: &Path) -> io::Result<()> {
    match std::fs::remove_file(path) {
        Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}
