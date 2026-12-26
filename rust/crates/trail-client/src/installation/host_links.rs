//! What a symbolic link and an executable file are on this host. The only place of the crate that
//! differs by operating system.

use std::io;
use std::path::Path;

/// Creates the symbolic link `link` pointing at the file `target`. Windows requires Developer Mode or
/// an elevated process for this.
pub(super) fn symlink_file(target: &Path, link: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(target, link)
    }
    #[cfg(windows)]
    {
        std::os::windows::fs::symlink_file(target, link)
    }
}

/// Whether `path` is (or links to) a file this host would run.
pub(super) fn is_executable(path: &Path) -> bool {
    trail_host::process::is_executable_file(path)
}
