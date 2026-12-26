//! Files and folders of this user's that other Trails of the same user share: the device owners'
//! folder and its locks.

use std::fs::File;
use std::io;
use std::path::Path;

/// Creates `directory` and its parents, readable and enterable only by this user.
pub fn create_user_directory(directory: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(directory)
}

/// Opens the lock file at `path` for reading and writing, creating it readable only by this user.
pub fn open_user_lock_file(path: &Path) -> io::Result<File> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)
}
