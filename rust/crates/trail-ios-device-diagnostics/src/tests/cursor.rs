use std::path::Path;

use crate::{FileIosDeviceCrashCursorStore, IosDeviceCrashCursorStore};

#[cfg(unix)]
fn is_private(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).unwrap().permissions().mode() & 0o077 == 0
}

#[cfg(windows)]
fn is_private(path: &Path) -> bool {
    trail_windows::protection(&trail_windows::open_entry(path).unwrap()).unwrap().user_only
}

#[test]
fn a_cursor_is_saved_private_and_read_back() {
    let parent = tempfile::tempdir().unwrap();
    let directory = parent.path().join("cursors");
    let store = FileIosDeviceCrashCursorStore::new(&directory);
    store.save("2026-11-26-100001", "00008130-001C2B3C4D5E6F78");
    assert_eq!(store.cursor("00008130-001C2B3C4D5E6F78").as_deref(), Some("2026-11-26-100001"));
    assert!(is_private(&directory.join("00008130-001C2B3C4D5E6F78.crash-cursor")));
    assert!(is_private(&directory));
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
