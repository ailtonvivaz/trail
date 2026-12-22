//! The reader of an app's data folder: what it lists, what it copies, what it refuses.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use rusqlite::Connection;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::{
    AndroidScreenshotCommand, AndroidScreenshotCommandExecuting, AndroidScreenshotCommandExecutionError,
    AndroidScreenshotCommandResult, AndroidScreenshotCommandTermination, AndroidShell,
};
use trail_base::TrailErrorCode;
use trail_diagnostics::AppDataContent;

use super::super::android_app_data_shell as shell;
use super::{AndroidAppDataCommandClient, AndroidAppDataReader};

const APPLICATION_ID: &str = "com.example.app";
const BOOT_IDENTITY: &str = "11111111-2222-3333-4444-555555555555";
const OTHER_BOOT_IDENTITY: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const SERIAL: &str = "emulator-5554";
const BOOT_PATH: &str = "/proc/sys/kernel/random/boot_id";
const PREFERENCES_LIST: &str = "trail-app-data-list' 'shared_prefs'";

type Handler = dyn Fn(&AndroidCommand) -> CommandResult + Send + Sync;

struct TextAdb {
    handler: Box<Handler>,
    commands: Mutex<Vec<AndroidCommand>>,
}

impl TextAdb {
    fn new(handler: impl Fn(&AndroidCommand) -> CommandResult + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { handler: Box::new(handler), commands: Mutex::default() })
    }

    fn commands(&self) -> Vec<AndroidCommand> {
        self.commands.lock().unwrap().clone()
    }
}

impl CommandRunner for TextAdb {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.commands.lock().unwrap().push(command.clone());
        Ok((self.handler)(&command))
    }
}

fn answer(code: i32, standard_output: &str, standard_error: &str) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(code),
        standard_output: standard_output.to_owned(),
        standard_error: standard_error.to_owned(),
    }
}

fn success(standard_output: &str) -> CommandResult {
    answer(0, standard_output, "")
}

fn last(command: &AndroidCommand) -> &str {
    command.arguments.last().map_or("", String::as_str)
}

/// `exec-out` over in-memory files; each read of a file takes its next version, and the last stays.
#[derive(Default)]
struct BinaryAdb {
    files: HashMap<String, Vec<Vec<u8>>>,
    positions: Mutex<HashMap<String, usize>>,
    arguments: Mutex<Vec<Vec<String>>>,
}

impl BinaryAdb {
    fn new<const N: usize>(files: [(&str, Vec<u8>); N]) -> Arc<Self> {
        let files = files.into_iter().map(|(path, data)| (path.to_owned(), vec![data])).collect();
        Arc::new(Self { files, ..Self::default() })
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.arguments.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidScreenshotCommandExecuting for BinaryAdb {
    async fn run(
        &self,
        command: AndroidScreenshotCommand,
        _timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        let arguments = command.arguments;
        self.arguments.lock().unwrap().push(arguments.clone());
        let found = (arguments.len() == 4 && arguments[..3] == ["-s", SERIAL, "exec-out"])
            .then(|| {
                self.files
                    .iter()
                    .find(|(path, _)| arguments[3].ends_with(&format!(" {}", AndroidShell::quote(path))))
            })
            .flatten();
        let Some((path, versions)) = found else {
            return Ok(AndroidScreenshotCommandResult::new(
                AndroidScreenshotCommandTermination::Exited(1),
                Vec::new(),
                b"missing fixture".to_vec(),
            ));
        };
        let mut positions = self.positions.lock().unwrap();
        let position = positions.entry(path.clone()).or_default();
        let data = &versions[(*position).min(versions.len() - 1)];
        *position += 1;
        let kept = data.len().min(command.standard_output_limit_bytes);
        let mut result = AndroidScreenshotCommandResult::new(
            AndroidScreenshotCommandTermination::Exited(0),
            data[..kept].to_vec(),
            Vec::new(),
        );
        result.standard_output_truncated = data.len() > command.standard_output_limit_bytes;
        Ok(result)
    }
}

struct TimedOutBinaryAdb;

#[async_trait]
impl AndroidScreenshotCommandExecuting for TimedOutBinaryAdb {
    async fn run(
        &self,
        _command: AndroidScreenshotCommand,
        _timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        Err(AndroidScreenshotCommandExecutionError::TimedOut)
    }
}

fn client(text: Arc<TextAdb>, binary: Arc<dyn AndroidScreenshotCommandExecuting>) -> AndroidAppDataCommandClient {
    AndroidAppDataCommandClient {
        adb_path: PathBuf::from("/fixture/adb"),
        serial: SERIAL.to_owned(),
        expected_boot_identity: BOOT_IDENTITY.to_owned(),
        command_runner: text,
        binary_executor: binary,
        timeout: Duration::from_secs(1),
    }
}

fn reader(text: Arc<TextAdb>, binary: Arc<dyn AndroidScreenshotCommandExecuting>) -> AndroidAppDataReader {
    AndroidAppDataReader::new(client(text, binary), APPLICATION_ID)
}

/// The snapshot folders left behind in `directory`.
fn snapshots(directory: &Path) -> Vec<String> {
    std::fs::read_dir(directory)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("trail-android-app-data-"))
        .collect()
}

#[tokio::test]
async fn discovery_takes_one_run_as_round_trip_and_classifies_the_known_sources() {
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(&format!("{BOOT_IDENTITY}\n"));
        }
        let script = last(command);
        let expected = command.arguments.len() == 4
            && command.arguments[..3] == ["-s", SERIAL, "shell"]
            && script.starts_with("run-as 'com.example.app' sh -c 'trail_root=$(pwd -P); ")
            && script.ends_with("; true'")
            && ["trail_list shared_prefs", "trail_list databases", "trail_list files/mmkv"]
                .iter()
                .all(|part| script.contains(part));
        assert!(expected, "unexpected command: {:?}", command.arguments);
        success(
            &[
                "prefs.xml",
                "===TRAIL===",
                "RKStorage",
                "app.db-wal",
                "app.db-shm",
                "===TRAIL===",
                "mmkv.default",
                "mmkv.default.crc",
            ]
            .join("\n"),
        )
    });

    let payload = reader(text.clone(), Arc::new(BinaryAdb::default())).list_sources().await.unwrap();

    let listed: Vec<String> =
        payload.sources.iter().map(|source| format!("{}:{}", source.kind.as_str(), source.source_id)).collect();
    assert_eq!(
        listed,
        ["asyncStorage:databases/RKStorage", "mmkv:files/mmkv/mmkv.default", "userDefaults:shared_prefs"]
    );
    let commands = text.commands();
    assert_eq!(commands.iter().filter(|command| last(command).contains("===TRAIL===")).count(), 1);
    assert_eq!(commands.len(), 2);
}

#[tokio::test]
async fn a_denied_run_as_is_a_truthful_empty_list() {
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(BOOT_IDENTITY);
        }
        answer(1, "", "run-as: package not debuggable")
    });

    let payload = reader(text, Arc::new(BinaryAdb::default())).list_sources().await.unwrap();

    assert!(payload.sources.is_empty());
    assert!(payload.note.unwrap().contains("not debuggable"));
}

#[tokio::test]
async fn shared_preferences_are_read_as_bytes_and_grouped_by_file() {
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(BOOT_IDENTITY);
        }
        assert!(last(command).contains(PREFERENCES_LIST), "unexpected command: {:?}", command.arguments);
        success("a.xml\nb.xml\n")
    });
    let binary = BinaryAdb::new([
        ("shared_prefs/a.xml", br#"<map><int name="x" value="1" /></map>"#.to_vec()),
        ("shared_prefs/b.xml", br#"<map><string name="y">two</string></map>"#.to_vec()),
    ]);

    let content = reader(text, binary.clone()).read_content("shared_prefs").await.unwrap();

    let AppDataContent::KeyValue { groups, truncated, .. } = content else {
        panic!("expected key-value App Data");
    };
    assert!(!truncated);
    let names: Vec<&str> = groups.iter().map(|group| group.name.as_str()).collect();
    assert_eq!(names, ["a.xml", "b.xml"]);
    assert_eq!(groups[0].entries[0].value, "1");
    assert_eq!(groups[1].entries[0].value, "two");
    for arguments in binary.arguments() {
        assert_eq!(arguments.len(), 4);
        assert_eq!(arguments[2], "exec-out");
        assert!(arguments[3].starts_with("run-as 'com.example.app' sh -c '"));
        for part in ["exec 3<", "realpath --", "exec cat <&3"] {
            assert!(arguments[3].contains(part), "{part}");
        }
    }
}

#[tokio::test]
async fn shared_preferences_keep_the_timeout_and_the_output_bound_errors() {
    let text = TextAdb::new(|command| {
        if last(command).contains(PREFERENCES_LIST) {
            return success("a.xml\n");
        }
        success(BOOT_IDENTITY)
    });

    let timeout = reader(text.clone(), Arc::new(TimedOutBinaryAdb)).read_content("shared_prefs").await.unwrap_err();
    assert_eq!(timeout.code, TrailErrorCode::Timeout);

    let binary = BinaryAdb::new([("shared_prefs/a.xml", vec![0x61; 32])]);
    let bounded = client(text, binary).read_binary("shared_prefs/a.xml", APPLICATION_ID, 8).await.unwrap_err();
    assert_eq!(bounded.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(bounded.detail_value("reason"), Some("output_bound"));
}

#[cfg(unix)]
#[test]
fn the_container_fence_rejects_a_link_escaping_an_app_data_root() {
    let fixture = tempfile::tempdir().unwrap();
    let container = fixture.path().join("container");
    let databases = container.join("databases");
    std::fs::create_dir_all(&databases).unwrap();
    let outside = fixture.path().join("outside.txt");
    std::fs::write(&outside, "secret").unwrap();
    std::os::unix::fs::symlink(&outside, databases.join("escape.db")).unwrap();

    let output = Command::new("/bin/sh")
        .args([
            "-c",
            &shell::canonical_file_script("exec cat <&3"),
            "trail-app-data-test",
            "databases/escape.db",
        ])
        .current_dir(&container)
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(73));
    assert!(output.stdout.is_empty());
}

#[test]
fn descriptor_fences_resolve_the_descriptor_of_the_run_as_shell() {
    let commands = [
        shell::read_file_command(APPLICATION_ID, "shared_prefs/example-native-sample.xml"),
        shell::file_exists_command(APPLICATION_ID, "databases/sample.db-wal"),
        shell::list_directory_command(APPLICATION_ID, "shared_prefs"),
        shell::discovery_command(APPLICATION_ID),
    ];

    for command in commands {
        assert!(command.contains("trail_shell_pid=$$"));
        assert!(command.contains("/proc/$trail_shell_pid/fd/3"));
        assert!(!command.contains("/proc/self/fd/3"));
    }
}

#[cfg(unix)]
#[test]
fn a_missing_optional_sidecar_is_a_successful_negative_probe() {
    let fixture = tempfile::tempdir().unwrap();
    let container = fixture.path().join("container");
    std::fs::create_dir_all(container.join("databases")).unwrap();

    let output = Command::new("/bin/sh")
        .args(["-c", &shell::file_exists_script(), "trail-app-data-exists", "databases/events-wal"])
        .current_dir(&container)
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(0));
    assert_eq!(String::from_utf8_lossy(&output.stdout), "missing\n");
    assert!(output.stderr.is_empty());
}

#[tokio::test]
async fn a_stable_database_and_wal_snapshot_is_read_and_every_local_copy_removed() {
    let fixture = tempfile::tempdir().unwrap();
    let database_path = fixture.path().join("remote.db");
    let writable = Connection::open(&database_path).unwrap();
    for pragma in ["PRAGMA journal_mode=WAL", "PRAGMA wal_autocheckpoint=0"] {
        writable.query_row(pragma, [], |_| Ok(())).unwrap();
    }
    writable.execute_batch("CREATE TABLE items(id INTEGER, value TEXT);").unwrap();
    writable.execute_batch("INSERT INTO items VALUES(1, 'from-wal');").unwrap();
    let file = |suffix: &str| std::fs::read(fixture.path().join(format!("remote.db{suffix}"))).unwrap();
    let paths = ["databases/items with space.db", "databases/items with space.db-wal", "databases/items with space.db-shm"];
    let binary = BinaryAdb::new([(paths[0], file("")), (paths[1], file("-wal")), (paths[2], file("-shm"))]);
    let text = TextAdb::new(move |command| {
        if last(command) == BOOT_PATH {
            return success(BOOT_IDENTITY);
        }
        let exists =
            paths.iter().any(|path| last(command).ends_with(&format!(" {}", AndroidShell::quote(path))));
        success(if exists { "present\n" } else { "missing\n" })
    });
    let mut reader = reader(text.clone(), binary.clone());
    reader.temporary_directory = fixture.path().to_owned();

    let page = reader.read_table(paths[0], "items", 0, 100, false).await.unwrap();

    assert_eq!(page.columns, ["id", "value"]);
    assert_eq!(page.rows, [["1", "from-wal"]]);
    assert!(snapshots(fixture.path()).is_empty());
    let read: Vec<String> = binary.arguments().into_iter().filter_map(|mut arguments| arguments.pop()).collect();
    assert!(read.iter().any(|command| command.ends_with(" 'databases/items with space.db-wal'")));
    assert!(!read.iter().any(|command| command.ends_with(" 'databases/items with space.db-shm'")));
    assert_eq!(text.commands().iter().filter(|command| last(command) == BOOT_PATH).count(), 3);
}

#[tokio::test]
async fn changing_generations_fail_retryably_and_leave_no_partial_snapshot() {
    let fixture = tempfile::tempdir().unwrap();
    let first = b"SQLite format 3\0generation-a".to_vec();
    let second = b"SQLite format 3\0generation-b".to_vec();
    let source_id = "databases/racing.db";
    let versions = vec![first.clone(), second.clone(), first, second];
    let binary =
        Arc::new(BinaryAdb { files: HashMap::from([(source_id.to_owned(), versions)]), ..BinaryAdb::default() });
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(BOOT_IDENTITY);
        }
        success("missing\n")
    });
    let mut reader = reader(text, binary);
    reader.temporary_directory = fixture.path().to_owned();

    let error = reader.read_content(source_id).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("unstable_snapshot"));
    assert!(snapshots(fixture.path()).is_empty());
}

#[tokio::test]
async fn cancelling_a_read_interrupts_sqlite_and_removes_the_local_snapshot() {
    let fixture = tempfile::tempdir().unwrap();
    let database_path = fixture.path().join("remote-cancel.db");
    let writable = Connection::open(&database_path).unwrap();
    writable.execute_batch("CREATE TABLE values_table(value INTEGER);").unwrap();
    drop(writable);
    let source_id = "databases/cancel.db";
    let binary = BinaryAdb::new([(source_id, std::fs::read(&database_path).unwrap())]);
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(BOOT_IDENTITY);
        }
        success("missing\n")
    });
    let mut reader = reader(text, binary);
    reader.temporary_directory = fixture.path().to_owned();

    // The snapshot is open and the query about to run: from here cancelling must interrupt SQLite.
    let (started, query_started) = tokio::sync::oneshot::channel();
    let read = tokio::spawn(async move {
        reader
            .with_sqlite_snapshot(source_id, true, move |database| {
                assert!(started.send(()).is_ok());
                database.scalar_int64(
                    "WITH RECURSIVE counter(value) AS (SELECT 1 UNION ALL SELECT value + 1 FROM counter \
                     WHERE value < 1000000000) SELECT sum(value) FROM counter",
                )
            })
            .await
    });
    query_started.await.unwrap();
    read.abort();
    assert!(read.await.unwrap_err().is_cancelled());

    // The blocking work ends on its own once interrupted; its folder goes with it.
    tokio::time::timeout(Duration::from_secs(10), async {
        while !snapshots(fixture.path()).is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn a_reboot_during_a_read_invalidates_the_captured_app_data() {
    let text = TextAdb::new(|command| {
        if last(command) == BOOT_PATH {
            return success(OTHER_BOOT_IDENTITY);
        }
        assert!(last(command).contains(PREFERENCES_LIST), "unexpected command: {:?}", command.arguments);
        success("")
    });

    let error = reader(text, Arc::new(BinaryAdb::default())).read_content("shared_prefs").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
}
