use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use tempfile::TempDir;

use crate::accessibility::accessibility_settings_targets;
use crate::tests::support::within;
use crate::{IosSimulatorPermissionsChangeWatcher, IosSimulatorWatchTarget};

fn temporary_directory() -> (TempDir, PathBuf) {
    let directory = TempDir::new().unwrap();
    let root = directory.path().canonicalize().unwrap();
    (directory, root)
}

fn write_atomically(path: &Path, contents: &str) {
    let temporary = path.with_extension("tmp");
    std::fs::write(&temporary, contents).unwrap();
    std::fs::rename(temporary, path).unwrap();
}

#[test]
fn the_watched_paths_are_the_simulators_tcc_locationd_and_bulletin_board_files() {
    let targets = IosSimulatorPermissionsChangeWatcher::permission_targets(Path::new("/tmp/device/data"));
    let expected = [
        ("/tmp/device/data/Library/TCC", vec!["TCC.db", "TCC.db-wal"]),
        ("/tmp/device/data/Library/Caches/locationd", vec!["clients.plist"]),
        ("/tmp/device/data/Library/BulletinBoard", vec!["VersionedSectionInfo.plist"]),
    ];
    assert_eq!(targets, expected.map(|(directory, files)| IosSimulatorWatchTarget::new(directory.into(), &files)));
}

#[tokio::test]
async fn appending_replacing_and_creating_a_missing_folder_each_signal() {
    let (_directory, root) = temporary_directory();
    let tcc = root.join("Library/TCC");
    std::fs::create_dir_all(&tcc).unwrap();
    let wal = tcc.join("TCC.db-wal");
    std::fs::write(&wal, "page").unwrap();
    let late = root.join("Library/BulletinBoard");
    let (mut changes, watcher) = IosSimulatorPermissionsChangeWatcher::start(
        vec![
            IosSimulatorWatchTarget::new(tcc.clone(), &["TCC.db", "TCC.db-wal"]),
            IosSimulatorWatchTarget::new(late.clone(), &["VersionedSectionInfo.plist"]),
        ],
        &root,
        "test",
    );

    // SQLite appends to the existing WAL: no entry of the folder changes.
    std::fs::OpenOptions::new().append(true).open(&wal).unwrap().write_all(b"more").unwrap();
    assert!(within(changes.next()).await.is_some());

    // A plist written to a temporary file and renamed over the old one.
    write_atomically(&tcc.join("TCC.db"), "one");
    assert!(within(changes.next()).await.is_some());

    // A folder that did not exist when the watch began, then its file.
    std::fs::create_dir_all(&late).unwrap();
    std::fs::write(late.join("VersionedSectionInfo.plist"), "sections").unwrap();
    assert!(within(changes.next()).await.is_some());

    assert!(watcher.open_source_count() > 0);
    watcher.stop();
    assert_eq!(watcher.open_source_count(), 0);
}

#[tokio::test]
async fn an_empty_write_ahead_log_that_comes_and_goes_is_no_signal() {
    let (_directory, root) = temporary_directory();
    let tcc = root.join("Library/TCC");
    std::fs::create_dir_all(&tcc).unwrap();
    std::fs::write(tcc.join("TCC.db"), "db").unwrap();
    let (mut changes, watcher) = IosSimulatorPermissionsChangeWatcher::start(
        vec![IosSimulatorWatchTarget::new(tcc.clone(), &["TCC.db", "TCC.db-wal"])],
        &root,
        "test",
    );

    let wal = tcc.join("TCC.db-wal");
    std::fs::write(&wal, "").unwrap();
    std::fs::remove_file(&wal).unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(300), changes.next()).await.is_err());

    // The real write is the first signal.
    write_atomically(&tcc.join("TCC.db"), "written");
    assert!(within(changes.next()).await.is_some());
    watcher.stop();
}

#[tokio::test]
async fn dropping_the_consumer_closes_every_descriptor() {
    let (_directory, root) = temporary_directory();
    let tcc = root.join("Library/TCC");
    std::fs::create_dir_all(&tcc).unwrap();
    std::fs::write(tcc.join("TCC.db"), "db").unwrap();
    let (changes, watcher) = IosSimulatorPermissionsChangeWatcher::start(
        vec![IosSimulatorWatchTarget::new(tcc, &["TCC.db", "TCC.db-wal"])],
        &root,
        "test",
    );
    // The folder and the database (the log does not exist).
    assert_eq!(watcher.open_source_count(), 2);
    drop(changes);
    assert_eq!(watcher.open_source_count(), 0);
}

#[tokio::test]
async fn the_accessibility_settings_watch_their_preference_files_and_a_write_signals() {
    let targets = accessibility_settings_targets(Path::new("/tmp/device/data"));
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].directory, Path::new("/tmp/device/data/Library/Preferences"));
    assert!(targets[0].files.iter().any(|file| file == "com.apple.Accessibility.plist"));

    let (_directory, root) = temporary_directory();
    let preferences = root.join("Library/Preferences");
    std::fs::create_dir_all(&preferences).unwrap();
    let plist = preferences.join("com.apple.Accessibility.plist");
    std::fs::write(&plist, "one").unwrap();
    let (mut changes, watcher) =
        IosSimulatorPermissionsChangeWatcher::start(accessibility_settings_targets(&root), &root, "ax-test");

    // cfprefsd writes a temporary file and renames it over the old one.
    write_atomically(&plist, "two-longer");
    assert!(within(changes.next()).await.is_some());
    watcher.stop();
}
