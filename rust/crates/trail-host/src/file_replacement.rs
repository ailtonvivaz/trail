//! Putting a finished file in the place of another.

use std::io;
use std::path::Path;

/// How long another program may hold the file that is replaced: an antivirus or an indexer opens a
/// file for a moment right after it is written.
#[cfg(windows)]
const HELD_FILE_WAIT: std::time::Duration = std::time::Duration::from_millis(1000);
#[cfg(windows)]
const HELD_FILE_RETRY: std::time::Duration = std::time::Duration::from_millis(20);

/// Renames `source` over `destination`. Windows refuses it while another program has either file
/// open, so there it is tried again for a moment.
pub fn replace_file(source: &Path, destination: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        // "Access is denied" and "the file is being used by another process".
        const HELD: [i32; 2] = [5, 32];
        let started = std::time::Instant::now();
        loop {
            match std::fs::rename(source, destination) {
                Err(error)
                    if error.raw_os_error().is_some_and(|code| HELD.contains(&code))
                        && destination.is_file()
                        && started.elapsed() < HELD_FILE_WAIT =>
                {
                    std::thread::sleep(HELD_FILE_RETRY);
                }
                other => return other,
            }
        }
    }
    #[cfg(not(windows))]
    std::fs::rename(source, destination)
}

#[cfg(all(test, windows))]
mod tests {
    use std::os::windows::fs::OpenOptionsExt;

    use super::*;

    #[test]
    fn a_file_another_program_holds_for_a_moment_is_replaced() {
        let folder = tempfile::tempdir().unwrap();
        let [new, old] = ["new", "old"].map(|name| folder.path().join(name));
        std::fs::write(&new, "new").unwrap();
        std::fs::write(&old, "old").unwrap();
        // Shared for reading alone, as a scanner may hold it.
        let held = std::fs::OpenOptions::new().read(true).share_mode(1).open(&old).unwrap();
        assert!(std::fs::rename(&new, &old).is_err());
        let release = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(100));
            drop(held);
        });
        replace_file(&new, &old).unwrap();
        release.join().unwrap();
        assert_eq!(std::fs::read(&old).unwrap(), b"new");
    }
}
