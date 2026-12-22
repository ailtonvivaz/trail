//! Who started the adb server, and what the steward may do to it. Nothing here runs adb.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android_device::{
    AndroidADBServerRecord, AndroidADBServerRecordStore, AndroidADBServerStarter, AndroidADBServerSteward,
    AndroidProcessIdentity, AndroidProcessInspecting, AndroidProcessStartTime,
};

fn at(unix_seconds: f64) -> AndroidProcessStartTime {
    AndroidProcessStartTime::from_unix_seconds(unix_seconds)
}

fn process(pid: i32, unix_seconds: f64) -> AndroidProcessIdentity {
    AndroidProcessIdentity { pid, started_at: at(unix_seconds) }
}

fn record(server_pid: i32, starter: AndroidProcessIdentity) -> AndroidADBServerRecord {
    AndroidADBServerRecord { server_pid, starter }
}

fn classify(
    record: Option<AndroidADBServerRecord>,
    listening: Option<i32>,
    is_alive: impl FnOnce(&AndroidProcessIdentity) -> bool,
) -> AndroidADBServerStarter {
    AndroidADBServerStarter::classify(record.as_ref(), listening, process(10, 1_000.0), is_alive)
}

#[test]
fn a_server_no_record_matches_is_another_programs() {
    let me = process(10, 1_000.0);
    assert_eq!(classify(None, Some(500), |_| true), AndroidADBServerStarter::OtherProgram);
    assert_eq!(classify(Some(record(400, me)), Some(500), |_| true), AndroidADBServerStarter::OtherProgram);
    assert_eq!(classify(Some(record(500, me)), None, |_| true), AndroidADBServerStarter::OtherProgram);
}

#[test]
fn the_starter_of_the_record_decides_whose_server_it_is() {
    let me = process(10, 1_000.0);
    let other = process(20, 1_000.0);
    assert_eq!(classify(Some(record(500, me)), Some(500), |_| true), AndroidADBServerStarter::ThisTrail);
    assert_eq!(classify(Some(record(500, other)), Some(500), |p| *p == other), AndroidADBServerStarter::OtherTrail);
    assert_eq!(classify(Some(record(500, other)), Some(500), |_| false), AndroidADBServerStarter::TrailGone);
}

#[test]
fn a_starters_pid_reused_by_another_process_still_counts_as_gone() {
    let other = process(20, 1_000.0);
    let reused = process(20, 1_060.0);
    assert_eq!(classify(Some(record(500, other)), Some(500), |p| *p == reused), AndroidADBServerStarter::TrailGone);
}

#[test]
fn the_record_survives_a_round_trip_through_its_file_in_the_shared_format() {
    let directory = tempfile::tempdir().unwrap();
    let store = AndroidADBServerRecordStore::new(directory.path().join("nested/adb-server.json"));
    assert_eq!(store.read(), None);
    let written = record(500, process(10, 978_308_200.5));
    store.write(&written).unwrap();
    assert_eq!(store.read(), Some(written));
    let json: serde_json::Value = serde_json::from_slice(&std::fs::read(&store.file).unwrap()).unwrap();
    assert_eq!(json, serde_json::json!({"serverPID": 500, "starter": {"pid": 10, "startedAt": 1000.5}}));
}

#[derive(Default)]
struct Machine {
    listening: Option<i32>,
    running: HashSet<i32>,
    /// When each server process started; a PID not listed started "just now" (after any `since`).
    start_times: HashMap<i32, AndroidProcessStartTime>,
    calls: Vec<Vec<String>>,
    start_fails: bool,
    /// How many `start-server` calls lose the race to another program: that one's server is already
    /// up, so ours exits 255 and the listener is the other program's (PID 777).
    races_lost: u32,
    /// How many `start-server` calls find another program's server already up: ours exits 0 (adb
    /// does when a server answers) and the listener (PID 888) started long before our command.
    already_up: u32,
}

#[derive(Clone)]
struct Fake(Arc<Mutex<Machine>>);

#[async_trait]
impl AndroidProcessInspecting for Fake {
    fn current(&self) -> AndroidProcessIdentity {
        process(10, 1_000.0)
    }

    async fn listening_adb_server_pid(&self) -> Option<i32> {
        self.0.lock().unwrap().listening
    }

    fn is_running(&self, process: &AndroidProcessIdentity) -> bool {
        *process == self.current() || self.0.lock().unwrap().running.contains(&process.pid)
    }

    fn start_time(&self, pid: i32) -> Option<AndroidProcessStartTime> {
        Some(self.0.lock().unwrap().start_times.get(&pid).copied().unwrap_or(AndroidProcessStartTime::DISTANT_FUTURE))
    }
}

impl CommandRunner for Fake {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut machine = self.0.lock().unwrap();
        machine.calls.push(command.arguments.clone());
        let mut exit = 0;
        match command.arguments.first().map(String::as_str) {
            Some("kill-server") => machine.listening = None,
            Some("start-server") if machine.races_lost > 0 => {
                machine.races_lost -= 1;
                machine.listening = Some(777);
                exit = 255;
            }
            Some("start-server") if machine.already_up > 0 => {
                machine.already_up -= 1;
                machine.listening = Some(888);
                machine.start_times.insert(888, at(1.0));
            }
            Some("start-server") if machine.start_fails => exit = 1,
            Some("start-server") => machine.listening = Some(501),
            _ => {}
        }
        Ok(CommandResult {
            termination: CommandTermination::Exited(exit),
            standard_output: String::new(),
            standard_error: String::new(),
        })
    }
}

struct Bench {
    fake: Fake,
    store: AndroidADBServerRecordStore,
    _directory: tempfile::TempDir,
}

impl Bench {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        Self {
            fake: Fake(Arc::new(Mutex::new(Machine { listening: Some(500), ..Machine::default() }))),
            store: AndroidADBServerRecordStore::new(directory.path().join("adb-server.json")),
            _directory: directory,
        }
    }

    fn steward_with(&self, adb_path: Option<&str>, another_uses_adb: bool) -> AndroidADBServerSteward<Fake> {
        AndroidADBServerSteward::new(
            adb_path.map(Into::into),
            self.fake.clone(),
            self.store.clone(),
            Arc::new(self.fake.clone()),
            Arc::new(move || Box::pin(async move { another_uses_adb })),
        )
    }

    fn steward(&self) -> AndroidADBServerSteward<Fake> {
        self.steward_with(Some("/sdk/adb"), false)
    }

    fn machine(&self) -> std::sync::MutexGuard<'_, Machine> {
        self.fake.0.lock().unwrap()
    }

    fn ours(&self, server_pid: i32) -> Option<AndroidADBServerRecord> {
        Some(record(server_pid, self.fake.current()))
    }
}

const ONCE: [&[&str]; 2] = [&["kill-server"], &["start-server"]];

#[tokio::test]
async fn restart_stops_and_starts_the_server_and_records_this_daemon_as_the_starter() {
    let bench = Bench::new();
    let steward = bench.steward();
    assert_eq!(steward.starter().await, AndroidADBServerStarter::OtherProgram);
    steward.restart(3).await.unwrap();
    assert_eq!(bench.machine().calls, ONCE);
    assert_eq!(bench.store.read(), bench.ours(501));
    assert_eq!(steward.starter().await, AndroidADBServerStarter::ThisTrail);
}

#[tokio::test]
async fn a_server_that_did_not_start_again_is_an_error_and_leaves_no_record() {
    let bench = Bench::new();
    bench.machine().start_fails = true;
    let error = bench.steward().restart(3).await.unwrap_err();
    assert_eq!(error.message, "The adb server did not start again.");
    assert_eq!(bench.store.read(), None);
}

#[tokio::test]
async fn a_start_that_lost_the_race_is_tried_again_and_the_record_names_our_server() {
    let bench = Bench::new();
    bench.machine().races_lost = 1;
    bench.steward().restart(3).await.unwrap();
    assert_eq!(bench.machine().calls, [ONCE, ONCE].concat());
    assert_eq!(bench.store.read(), bench.ours(501));
}

#[tokio::test]
async fn losing_the_race_every_time_is_an_error_and_never_records_another_programs_server() {
    let bench = Bench::new();
    bench.machine().races_lost = 99;
    let error = bench.steward().restart(3).await.unwrap_err();
    assert_eq!(error.message, "Another program started the adb server again before Trail could.");
    assert_eq!(bench.machine().calls.iter().filter(|call| call[0] == "start-server").count(), 3);
    assert_eq!(bench.store.read(), None);
}

#[tokio::test]
async fn a_server_already_up_before_trails_start_is_never_recorded_as_trails() {
    let bench = Bench::new();
    bench.machine().start_times.insert(500, at(1_000.0));
    assert!(!bench.steward().record_started_server(at(1_500.0)).await);
    assert_eq!(bench.store.read(), None);
}

#[tokio::test]
async fn a_start_that_exits_zero_because_another_programs_server_answered_is_not_a_restart() {
    let bench = Bench::new();
    bench.machine().already_up = 99;
    assert!(bench.steward().restart(3).await.is_err());
    assert_eq!(bench.store.read(), None);
}

#[tokio::test]
async fn the_automatic_restart_kills_once_and_never_kills_the_winners_server() {
    let bench = Bench::new();
    bench.store.write(&record(500, process(20, 900.0))).unwrap();
    bench.machine().races_lost = 99;
    let steward = bench.steward();
    assert!(!steward.restart_if_left_by_trail().await);
    assert_eq!(bench.machine().calls, ONCE);
    assert_eq!(steward.starter().await, AndroidADBServerStarter::OtherProgram);
}

#[tokio::test]
async fn without_an_sdk_adb_there_is_nothing_to_restart_with() {
    let bench = Bench::new();
    assert!(bench.steward_with(None, false).restart(3).await.is_err());
    assert!(bench.machine().calls.is_empty());
}

#[tokio::test]
async fn a_server_this_daemon_started_is_recorded_after_its_own_start() {
    let bench = Bench::new();
    bench.machine().start_times.insert(500, at(2_000.0));
    assert!(bench.steward().record_started_server(at(1_500.0)).await);
    assert_eq!(bench.store.read(), bench.ours(500));
}

#[tokio::test]
async fn a_server_left_by_a_trail_that_quit_is_restarted_without_asking_once() {
    let bench = Bench::new();
    bench.store.write(&record(500, process(20, 900.0))).unwrap();
    let steward = bench.steward();
    assert!(steward.restart_if_left_by_trail().await);
    assert_eq!(bench.machine().calls, ONCE);
    // Now this daemon started it: nothing more to do by itself.
    assert!(!steward.restart_if_left_by_trail().await);
    assert_eq!(bench.machine().calls.len(), 2);
}

#[tokio::test]
async fn a_server_of_another_program_or_of_a_running_trail_is_never_restarted_by_itself() {
    let bench = Bench::new();
    let steward = bench.steward();
    assert!(!steward.restart_if_left_by_trail().await);
    assert!(!steward.restart_for_local_network_intent().await);
    bench.machine().running.insert(30);
    bench.store.write(&record(500, process(30, 950.0))).unwrap();
    assert!(!steward.restart_if_left_by_trail().await);
    assert!(!steward.restart_for_local_network_intent().await);
    assert!(bench.machine().calls.is_empty());
}

#[tokio::test]
async fn a_server_left_by_a_quit_trail_is_kept_while_another_trail_uses_adb() {
    let bench = Bench::new();
    bench.store.write(&record(500, process(20, 900.0))).unwrap();
    let steward = bench.steward_with(Some("/sdk/adb"), true);
    assert!(!steward.restart_if_left_by_trail().await);
    assert!(!steward.restart_for_local_network_intent().await);
    assert!(bench.machine().calls.is_empty());
    // The restart the person agreed to still runs.
    steward.restart(3).await.unwrap();
    assert_eq!(bench.machine().calls, ONCE);
}
