//! The `inotifyd` signal of an app's data folders: its lines and the one watcher per app.

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android::command::AndroidCommand;
use trail_android::{AndroidApplicationContextEventStream, AndroidApplicationContextEventStreamOpening};
use trail_base::{Buffering, ThrowingEventSender, TrailError, throwing_event_stream};

use crate::{AndroidAppDataChangeHub, AndroidAppDataInotify, AndroidAppDataInotifyEvent, AndroidAppDataWatchKey};

#[derive(Default)]
struct Script {
    sender: Option<ThrowingEventSender<String, TrailError>>,
    command: Option<AndroidCommand>,
    opens: usize,
    cancels: usize,
}

/// An `inotifyd` whose lines the test writes; counts opens and cancels.
#[derive(Default)]
struct ScriptedOpener(Arc<Mutex<Script>>);

impl ScriptedOpener {
    fn emit(&self, line: &str) {
        let sender = self.0.lock().unwrap().sender.clone().unwrap();
        sender.send(line.to_owned());
    }

    fn opens(&self) -> usize {
        self.0.lock().unwrap().opens
    }

    fn cancels(&self) -> usize {
        self.0.lock().unwrap().cancels
    }
}

impl AndroidApplicationContextEventStreamOpening for ScriptedOpener {
    fn open(&self, command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let (sender, lines) = throwing_event_stream(Buffering::Unbounded);
        let mut script = self.0.lock().unwrap();
        script.sender = Some(sender.clone());
        script.command = Some(command);
        script.opens += 1;
        let state = self.0.clone();
        AndroidApplicationContextEventStream::new(lines, move || {
            state.lock().unwrap().cancels += 1;
            sender.finish();
        })
    }
}

fn key() -> AndroidAppDataWatchKey {
    AndroidAppDataWatchKey {
        serial: "emulator-5556".to_owned(),
        boot_identity: "boot-1".to_owned(),
        application_id: "com.example.app".to_owned(),
    }
}

fn hub() -> (Arc<ScriptedOpener>, Arc<AndroidAppDataChangeHub>) {
    let opener = Arc::new(ScriptedOpener::default());
    let hub = AndroidAppDataChangeHub::new(opener.clone());
    (opener, hub)
}

#[test]
fn inotifyd_lines_classify_into_content_and_structure() {
    use AndroidAppDataInotifyEvent::{Content, Structure};
    for (line, expected) in [
        ("n\tshared_prefs\tspike.xml\r", Content),
        ("w\tshared_prefs\tspike.xml", Content),
        ("c\tdatabases\tspike.db-wal\r", Content),
        ("y\tfiles/mmkv\tdefault", Content),
        ("n\tfiles\tmmkv\r", Structure),
        ("n\t.\tshared_prefs", Structure),
        ("D\tfiles\r", Structure),
        ("d\t.\tdatabases", Structure),
        ("D\tdatabases", Structure),
        ("x\tshared_prefs", Structure),
    ] {
        assert_eq!(AndroidAppDataInotify::event(line), Some(expected), "{line:?}");
    }
}

#[test]
fn a_diagnostic_or_an_unwatched_folder_is_not_an_event() {
    for line in [
        "inotifyd: files/mmkv: No such file or directory",
        "run-as: package not debuggable: com.example.app",
        "n\tcache\tx",
        "n\tfiles\tstate.json.tmp",
        "y\tfiles\tstate.json",
        "n\t.\tnewdir",
        "",
    ] {
        assert_eq!(AndroidAppDataInotify::event(line), None, "{line:?}");
    }
}

#[test]
fn event_lines_are_told_from_diagnostics() {
    assert!(AndroidAppDataInotify::is_event_line("n\tfiles\tstate.json\r"));
    assert!(!AndroidAppDataInotify::is_event_line("inotifyd: files/mmkv: No such file or directory"));
    assert!(!AndroidAppDataInotify::is_event_line("run-as: package not debuggable: com.example.app"));
}

#[test]
fn the_remote_command_runs_inotifyd_as_the_app_over_the_folders_present() {
    let command = AndroidAppDataInotify::remote_command("com.example.app");

    assert!(command.starts_with("run-as 'com.example.app' sh -c '"));
    for part in [
        "for d in shared_prefs databases files/mmkv; do [ -d \"$d\" ]",
        "\"$d:cwndmyDMx\"",
        "for d in . files; do",
        "\"$d:ndmyDMx\"",
        "exec inotifyd - \"$@\"",
    ] {
        assert!(command.contains(part), "{part}");
    }
}

#[tokio::test]
async fn one_watcher_per_app_tells_every_subscriber_of_a_content_change() {
    let (opener, hub) = hub();
    let mut first = hub.changes(&key(), Path::new("/adb"));
    let mut second = hub.changes(&key(), Path::new("/adb"));
    assert_eq!(opener.opens(), 1);
    let command = opener.0.lock().unwrap().command.clone().unwrap();
    assert_eq!(command.arguments[..4], ["-s", "emulator-5556", "shell", "-tt"]);

    opener.emit("w\tshared_prefs\tprefs.xml\r");

    assert_eq!(first.next().await, Some(()));
    assert_eq!(second.next().await, Some(()));
}

#[tokio::test]
async fn a_folder_born_ends_the_streams_after_a_signal_and_the_next_opens_a_new_watcher() {
    let (opener, hub) = hub();
    let mut stream = hub.changes(&key(), Path::new("/adb"));

    opener.emit("n\tfiles\tmmkv");

    let mut signals = 0;
    while stream.next().await.is_some() {
        signals += 1;
    }
    assert_eq!(signals, 1);
    assert_eq!(opener.cancels(), 1);
    let _again = hub.changes(&key(), Path::new("/adb"));
    assert_eq!(opener.opens(), 2);
}

#[tokio::test]
async fn the_last_subscriber_leaving_stops_the_remote_watcher() {
    let (opener, hub) = hub();
    let first = hub.changes(&key(), Path::new("/adb"));
    let second = hub.changes(&key(), Path::new("/adb"));

    drop(first);
    assert_eq!(opener.cancels(), 0);
    drop(second);

    tokio::time::timeout(Duration::from_secs(1), async {
        while opener.cancels() != 1 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}
