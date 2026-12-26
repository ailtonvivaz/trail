//! Files and folders only this user may open: crash reports and logs of the device are private.

use std::fs::{self, File};
use std::io;
use std::path::Path;

/// Creates the folder at `path`, whose parent exists, for this user alone.
pub(crate) fn create_directory(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().mode(0o700).create(path)
}

/// Creates `directory` and its missing parents, owner-only.
pub(crate) fn private_directory(directory: &Path) -> io::Result<()> {
    let missing: Vec<&Path> = directory.ancestors().take_while(|path| !path.exists()).collect();
    for path in missing.into_iter().rev() {
        match create_directory(path) {
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            other => other?,
        }
    }
    restrict(directory, true)
}

/// Creates the file at `path`, which must not exist, for this user alone.
pub(crate) fn create_file(path: &Path) -> io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
}

/// Lets only this user open what is at `path`.
pub(crate) fn restrict(path: &Path, is_directory: bool) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mode = if is_directory { 0o700 } else { 0o600 };
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
}
