use std::path::Path;
use std::sync::{Arc, Mutex};

use trail_android::command::{CommandError, CommandResult};
use trail_device::{DeviceLockErrors, DeviceRotationLockChangeObserving, DeviceRotationLockConnection};
use trail_runtime::DeviceSessionConnection;

use super::*;
use crate::AndroidDeviceSessionConnection;
use crate::AndroidRotationJournal;
use crate::test_support::*;

struct ShellState {
    mode: String,
    commands: Vec<Vec<String>>,
}

/// Answers the adb shell reads and writes of the rotation lock like a phone's window manager:
/// `cmd window user-rotation` prints `free` or `lock N`.
struct RotationShell {
    state: Mutex<ShellState>,
    accelerometer: String,
    user_rotation: String,
    /// `Surface.ROTATION_*` of the default display (the interface as drawn now).
    display_rotation: i64,
}

impl RotationShell {
    fn new() -> Self {
        Self {
            state: Mutex::new(ShellState { mode: "free".to_owned(), commands: Vec::new() }),
            accelerometer: "1".to_owned(),
            user_rotation: "0".to_owned(),
            display_rotation: 1,
        }
    }

    fn with_mode(mode: &str) -> Arc<Self> {
        let shell = Self::new();
        shell.set_mode(mode);
        Arc::new(shell)
    }

    fn set_mode(&self, value: &str) {
        lock(&self.state).mode = value.to_owned();
    }

    fn mode(&self) -> String {
        lock(&self.state).mode.clone()
    }

    fn writes(&self) -> Vec<Vec<String>> {
        let commands = lock(&self.state).commands.clone();
        commands.into_iter().filter(|words| words.iter().any(|word| word == "free" || word == "lock")).collect()
    }
}

impl CommandRunner for RotationShell {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let words: Vec<String> =
            command.arguments.iter().skip_while(|word| *word != "shell").skip(1).cloned().collect();
        let mut state = lock(&self.state);
        state.commands.push(words.clone());
        let joined = words.join(" ");
        let output = if let Some(rest) = joined.strip_prefix("cmd window user-rotation") {
            match rest.split_whitespace().collect::<Vec<_>>()[..] {
                ["free"] => {
                    state.mode = "free".to_owned();
                    String::new()
                }
                ["lock", turns] => {
                    state.mode = format!("lock {turns}");
                    String::new()
                }
                _ => format!("{}\n", state.mode),
            }
        } else if joined == "settings get system accelerometer_rotation" {
            format!("{}\n", self.accelerometer)
        } else if joined == "settings get system user_rotation" {
            format!("{}\n", self.user_rotation)
        } else if joined == "dumpsys display" {
            format!(
                "  mBaseDisplayInfo=DisplayInfo{{\"Built-in Screen\", displayId 0, real 1080 x 2400, \
                 rotation {}, density 400 (400 x 400)}}\n",
                self.display_rotation
            )
        } else if joined == "getprop sys.boot_completed" {
            "1\n".to_owned()
        } else {
            String::new()
        };
        Ok(exited(0, output, ""))
    }
}

fn rotation(shell: &Arc<RotationShell>, folder: &Path) -> AndroidInterfaceRotation {
    AndroidInterfaceRotation {
        journal: folder.join("rotation-lock").join("device.json"),
        adb_path: "adb".into(),
        transport_id: "7".to_owned(),
        executor: shell.clone(),
    }
}

fn lock_state(automatic: bool, changed_by_trail: bool, locked_turns: Option<i64>) -> DeviceRotationLock {
    DeviceRotationLock { automatic, changed_by_trail, locked_turns }
}

fn temporary() -> tempfile::TempDir {
    tempfile::tempdir().expect("a folder")
}

#[test]
fn parses_what_the_window_manager_prints_for_the_user_rotation() {
    assert_eq!(parse_user_rotation("free\n"), Some(None));
    assert_eq!(parse_user_rotation("lock 0"), Some(Some(0)));
    assert_eq!(parse_user_rotation("lock 3\n"), Some(Some(3)));
    for unreadable in ["lock 4", "lock -1", "lock x", "free 1", "lock", "", "Error: unknown command"] {
        assert_eq!(parse_user_rotation(unreadable), None, "{unreadable}");
    }
}

#[tokio::test]
async fn reads_automatic_and_locked_and_changed_by_trail_is_the_journal() {
    let folder = temporary();
    let shell = Arc::new(RotationShell::new());
    let rotation = rotation(&shell, folder.path());
    assert_eq!(rotation.state().await.expect("read"), lock_state(true, false, None));

    // A lock the user (or an app) made is the device's, not Trail's.
    shell.set_mode("lock 2");
    assert_eq!(rotation.state().await.expect("read"), lock_state(false, false, Some(2)));

    std::fs::create_dir_all(rotation.journal.parent().expect("a parent")).expect("created");
    std::fs::write(&rotation.journal, "{}").expect("written");
    assert!(rotation.state().await.expect("read").changed_by_trail);
}

#[tokio::test]
async fn an_unreadable_answer_is_an_error_never_a_guess() {
    let folder = temporary();
    let rotation = rotation(&RotationShell::with_mode("unexpected"), folder.path());
    assert!(rotation.state().await.is_err());
}

#[tokio::test]
async fn locking_journals_the_users_settings_first_and_holds_the_rotation_the_interface_has() {
    let folder = temporary();
    let shell =
        Arc::new(RotationShell { user_rotation: "null".to_owned(), display_rotation: 3, ..RotationShell::new() });
    let rotation = rotation(&shell, folder.path());

    rotation.set_automatic(false).await.expect("locked");

    assert!(rotation.journal.exists());
    assert_eq!(shell.writes(), [["cmd", "window", "user-rotation", "lock", "3"]]);
    assert_eq!(rotation.state().await.expect("read"), lock_state(false, true, Some(3)));
}

#[tokio::test]
async fn turning_it_automatic_settles_the_restoration_trail_owed_and_drops_the_journal() {
    let folder = temporary();
    let shell = Arc::new(RotationShell { user_rotation: "2".to_owned(), ..RotationShell::new() });
    let rotation = rotation(&shell, folder.path());
    rotation.set_automatic(false).await.expect("locked");
    assert!(rotation.journal.exists());

    rotation.set_automatic(true).await.expect("automatic");

    assert!(!rotation.journal.exists());
    assert_eq!(rotation.state().await.expect("read"), lock_state(true, false, None));
    // Ending the Session now restores nothing: the user chose.
    rotation.restore().await.expect("nothing to restore");
    assert_eq!(shell.writes().iter().filter(|words| words.contains(&"free".to_owned())).count(), 1);
}

#[tokio::test]
async fn a_device_already_locked_is_left_as_it_is_with_no_write_and_no_journal() {
    let folder = temporary();
    let shell = RotationShell::with_mode("lock 1");
    let rotation = rotation(&shell, folder.path());

    rotation.set_automatic(false).await.expect("already locked");

    assert!(shell.writes().is_empty());
    assert!(!rotation.journal.exists());
    assert_eq!(rotation.state().await.expect("read"), lock_state(false, false, Some(1)));
}

#[tokio::test]
async fn automatic_with_no_journal_is_a_plain_free() {
    let folder = temporary();
    let shell = RotationShell::with_mode("lock 1");
    let rotation = rotation(&shell, folder.path());

    rotation.set_automatic(true).await.expect("automatic");

    assert_eq!(shell.writes(), [["cmd", "window", "user-rotation", "free"]]);
    assert!(!rotation.journal.exists());
    assert!(rotation.state().await.expect("read").automatic);
}

#[tokio::test]
async fn the_lock_from_turning_the_device_is_the_same_journal_the_lock_reads() {
    let folder = temporary();
    let shell = Arc::new(RotationShell::new());
    let rotation = rotation(&shell, folder.path());

    rotation.set(DevicePhysicalOrientation::LandscapeLeft).await.expect("turned");

    assert_eq!(rotation.state().await.expect("read"), lock_state(false, true, Some(1)));
    // Ending the Session gives the user's own automatic rotation back.
    rotation.restore().await.expect("restored");
    assert_eq!(rotation.state().await.expect("read"), lock_state(true, false, None));
}

// The Session's rotation lock signal

fn connection(folder: &Path) -> (Arc<AndroidDeviceSessionConnection>, Arc<RotationShell>) {
    let shell = Arc::new(RotationShell::new());
    let runner_shell = shell.clone();
    let journal = folder.join("device.json");
    let connection = make_connection_with(&DeviceShell::new(), |parts| {
        parts.command_runner = runner_shell;
        parts.rotation = Some(AndroidRotationJournal { file: journal, transport_id: "7".to_owned() });
    });
    (connection, shell)
}

#[tokio::test]
async fn before_the_runner_there_is_no_rotation_signal_but_the_read_answers_over_adb() {
    let folder = temporary();
    let (connection, _) = connection(folder.path());
    assert_eq!(
        connection.rotation_lock_changes().await.map(|_| ()).unwrap_err(),
        TrailError::device_locked("rotation lock changes")
    );
    assert!(connection.rotation_lock().await.expect("read").automatic);
    connection.shutdown().await;
}

#[tokio::test]
async fn the_runners_settings_push_and_trails_own_change_signal_and_a_push_that_ends_finishes() {
    let folder = temporary();
    let (connection, _) = connection(folder.path());
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    eventually(|| runner.is_subscribed_to_settings()).await;
    let mut changes = connection.rotation_lock_changes().await.expect("changes");

    runner.push_settings_change();
    assert_eq!(changes.next().await, Some(()));

    connection.set_rotation_automatic(false).await.expect("locked");
    assert_eq!(changes.next().await, Some(()));
    assert_eq!(connection.rotation_lock().await.expect("read"), lock_state(false, true, Some(1)));

    runner.end_settings_push();
    assert_eq!(changes.next().await, None);
    connection.shutdown().await;
}

#[tokio::test]
async fn ending_the_session_restores_the_rotation_trail_locked() {
    let folder = temporary();
    let (connection, shell) = connection(folder.path());
    connection.set_rotation_automatic(false).await.expect("locked");
    assert_eq!(shell.mode(), "lock 1");

    let report = connection.shutdown().await;

    assert!(report.failures.is_empty());
    assert_eq!(shell.mode(), "free");
}
