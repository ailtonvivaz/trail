//! Replacing a file whole, with the permissions a new file normally gets (or those the file it
//! replaces had). A document only the user may read goes through `secure_file`.

use std::io::{self, Write};
use std::path::Path;

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "state-files");

/// Writes a sibling temporary file and renames it over `path`: a reader sees the old content or
/// the new, never a part of one.
pub fn write(path: &Path, data: &[u8]) -> io::Result<()> {
    swap(path, data, true)
}

/// Like [`write`], without waiting for the disk: for a file that means nothing after a power loss.
pub(crate) fn replace(path: &Path, data: &[u8]) -> io::Result<()> {
    swap(path, data, false)
}

fn swap(path: &Path, data: &[u8], reaches_disk: bool) -> io::Result<()> {
    let mut name = std::ffi::OsString::from(".");
    name.push(path.file_name().unwrap_or_default());
    name.push(format!(".{}.tmp", uuid::Uuid::new_v4()));
    let temporary = path.with_file_name(name);
    let written = (|| {
        let mut file = std::fs::File::create_new(&temporary)?;
        file.write_all(data)?;
        match std::fs::metadata(path) {
            Ok(existing) => file.set_permissions(existing.permissions())?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        if reaches_disk {
            file.sync_all()?;
        }
        trail_host::replace_file(&temporary, path)
    })();
    if written.is_err()
        && let Err(error) = std::fs::remove_file(&temporary)
        && error.kind() != io::ErrorKind::NotFound
    {
        LOG.debug("A temporary file was not removed after a failed write", &[("cause", LogValue::error(&error))]);
    }
    written
}

/// Creates the folder `path` is in, then writes it.
pub(crate) fn write_creating_folder(path: &Path, data: &[u8]) -> io::Result<()> {
    if let Some(folder) = path.parent().filter(|folder| !folder.as_os_str().is_empty()) {
        std::fs::create_dir_all(folder)?;
    }
    write(path, data)
}
