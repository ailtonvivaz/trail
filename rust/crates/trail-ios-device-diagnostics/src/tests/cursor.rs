use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use crate::{FileIosDeviceCrashCursorStore, IosDeviceCrashCursorStore};

fn mode(path: &Path) -> u32 {
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[test]
fn a_cursor_is_saved_private_and_read_back() {
    let parent = tempfile::tempdir().unwrap();
    let directory = parent.path().join("cursors");
    let store = FileIosDeviceCrashCursorStore::new(&directory);
    store.save("2026-11-26-100001", "00008130-001C2B3C4D5E6F78");
    assert_eq!(store.cursor("00008130-001C2B3C4D5E6F78").as_deref(), Some("2026-11-26-100001"));
    assert_eq!(mode(&directory.join("00008130-001C2B3C4D5E6F78.crash-cursor")), 0o600);
    assert_eq!(mode(&directory), 0o700);
}

#[test]
fn an_identifier_that_could_escape_the_folder_is_neither_written_nor_read() {
    for udid in ["../escape", "a/b", "/", "", ".."] {
        let parent = tempfile::tempdir().unwrap();
        let directory = parent.path().join("cursors");
        let store = FileIosDeviceCrashCursorStore::new(&directory);
        store.save("2026-11-26-100001", udid);
        assert_eq!(store.cursor(udid), None, "{udid}");
        let created = std::fs::read_dir(parent.path()).unwrap().count();
        assert!(created <= 1, "{udid}");
        let inside = std::fs::read_dir(&directory).map_or(0, Iterator::count);
        assert_eq!(inside, 0, "{udid}");
    }
}
