//! What the protected files of this crate share on Windows.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::windows::fs::OpenOptionsExt;
use std::path::Path;

use trail_windows::Protection;

/// `FILE_FLAG_OPEN_REPARSE_POINT`: a link in place of a file is opened itself, and is no regular
/// file.
pub(crate) const OPEN_LINK_ITSELF: u32 = 0x0020_0000;

/// Opens a file for reading without following a link.
pub(crate) fn open_for_reading(path: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).custom_flags(OPEN_LINK_ITSELF).open(path)
}

/// Who may open the file or folder at `path`.
pub(crate) fn protection_of(path: &Path) -> io::Result<Protection> {
    trail_windows::protection(&trail_windows::open_entry(path)?)
}

/// Keeps everyone but this user out of the folder and of what is created in it, whoever is let into
/// the folders above it later. A folder already so is left alone: Windows writes an access list
/// again into everything the folder holds.
pub(crate) fn make_directory_private(directory: &Path) -> io::Result<()> {
    let folder = trail_windows::open_entry(directory)?;
    let protection = trail_windows::protection(&folder)?;
    if protection.user_only && !protection.inherits {
        return Ok(());
    }
    trail_windows::restrict_to_user(&folder, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_private_folder_stays_private_when_the_one_above_is_opened() {
        let root = tempfile::tempdir().unwrap();
        // Private from the start, only because the folder above it is.
        trail_windows::restrict_to_user(&trail_windows::open_entry(root.path()).unwrap(), true).unwrap();
        let runtime = root.path().join("runtime");
        std::fs::create_dir(&runtime).unwrap();
        make_directory_private(&runtime).unwrap();
        let granted = std::process::Command::new("icacls")
            .arg(root.path())
            .args(["/grant", "*S-1-1-0:(OI)(CI)RX"])
            .output()
            .unwrap();
        assert!(granted.status.success(), "{granted:?}");
        assert!(!protection_of(root.path()).unwrap().user_only);
        assert!(protection_of(&runtime).unwrap().user_only);
    }
}
