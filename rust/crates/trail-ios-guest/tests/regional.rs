#![cfg(target_os = "macos")]

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use chrono_tz::Tz;
use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{
    IosSimulatorRegionalEnvironment, IosSimulatorRegionalSupport, IosSimulatorStatusBarClock,
    IosSimulatorStatusBarOverriding, IosSimulatorStatusBarTimeRecord, IosSimulatorTimeZoneFiles,
    IosSimulatorTimeZoneRecord,
};
use trail_ios_toolchain::{
    IosSimulatorConfiguration, SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult,
    SimulatorCommandTermination, SimulatorRunningCommand,
};

fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

/// 2026-12-24 21:41 UTC.
const EVENING: u64 = 1_798_148_460;

fn device(identifier: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, identifier).unwrap()
}

fn strings(values: &[&str]) -> Option<Vec<String>> {
    Some(values.iter().map(|value| (*value).to_owned()).collect())
}

/// A Simulator guest in memory: `launchd_sim`'s `TZ` and SpringBoard, whose pid changes on each
/// kickstart. Records every `simctl spawn` without its udid.
#[derive(Default)]
struct Guest {
    state: Mutex<GuestState>,
}

#[derive(Default)]
struct GuestState {
    time_zone: Option<String>,
    spring_board_pid: i32,
    /// What `launchctl getenv TZ` does when TZ is unset: exit code and stderr.
    unset_getenv: (i32, String),
    commands: Vec<Vec<String>>,
}

impl Guest {
    fn new(time_zone: Option<&str>) -> Arc<Self> {
        let guest = Self::default();
        {
            let mut state = guest.state.lock().unwrap();
            state.time_zone = time_zone.map(str::to_owned);
            state.spring_board_pid = 100;
        }
        Arc::new(guest)
    }

    fn commands(&self) -> Vec<Vec<String>> {
        self.state.lock().unwrap().commands.clone()
    }

    fn kickstarted(&self) -> bool {
        self.commands().iter().any(|command| command.iter().any(|word| word == "kickstart"))
    }
}

#[async_trait]
impl SimulatorCommandExecuting for Guest {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        let mut state = self.state.lock().unwrap();
        let arguments: Vec<String> = command.arguments[3..].to_vec();
        state.commands.push(arguments.clone());
        let words: Vec<&str> = arguments.iter().map(String::as_str).collect();
        let (mut code, mut output, mut error) = (0, String::new(), String::new());
        match words.as_slice() {
            ["launchctl", "getenv", "TZ"] => match &state.time_zone {
                Some(zone) => output = format!("{zone}\n"),
                None => (code, error) = state.unset_getenv.clone(),
            },
            ["launchctl", "setenv", "TZ", zone] => state.time_zone = Some((*zone).to_owned()),
            ["launchctl", "unsetenv", "TZ"] => state.time_zone = None,
            ["launchctl", "kickstart", ..] => state.spring_board_pid += 1,
            ["launchctl", "print", _] => {
                output = format!("{{\n\tstate = running\n\tpid = {}\n}}\n", state.spring_board_pid);
            }
            _ => code = 64,
        }
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(code),
            standard_output: output,
            standard_error: error,
        })
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("the regional environment uses only finite Simulator commands")
    }
}

fn environment(guest: Arc<Guest>, data: &TempDir) -> IosSimulatorRegionalEnvironment {
    let mut configuration = IosSimulatorConfiguration::new(data.path());
    configuration.xcrun_path = "/usr/bin/xcrun-regional-test".to_owned();
    IosSimulatorRegionalEnvironment::with_timing(
        &configuration,
        guest,
        Duration::from_millis(1),
        Duration::from_secs(30),
    )
}

fn record(time_zone: &str, boot_identity: Option<&str>) -> IosSimulatorTimeZoneRecord {
    IosSimulatorTimeZoneRecord { time_zone: time_zone.to_owned(), boot_identity: boot_identity.map(str::to_owned) }
}

#[test]
fn the_guest_tools_answer_becomes_the_lists_offered() {
    let full = IosSimulatorRegionalSupport::from_json(
        r#"{"languages":["en","pt-BR"],"regions":["BR","US"],"timeZones":["America/Sao_Paulo"]}"#,
    );
    assert_eq!(
        full,
        Some(IosSimulatorRegionalSupport {
            languages: strings(&["en", "pt-BR"]),
            regions: strings(&["BR", "US"]),
            time_zones: strings(&["America/Sao_Paulo"]),
        })
    );
    let partial = IosSimulatorRegionalSupport::from_json(r#"{"languages":null,"regions":["BR"],"timeZones":[]}"#);
    assert_eq!(
        partial,
        Some(IosSimulatorRegionalSupport { languages: None, regions: strings(&["BR"]), time_zones: None })
    );
    let nothing = r#"{"languages":null,"regions":null,"timeZones":null}"#;
    assert_eq!(IosSimulatorRegionalSupport::from_json(nothing), None);
    assert_eq!(IosSimulatorRegionalSupport::from_json("dyld: Library not loaded"), None);
}

#[tokio::test]
async fn a_new_boot_gets_the_recorded_zone_back_and_spring_board_restarts() {
    let data = TempDir::new().unwrap();
    let id = device("IOS-REGIONAL-REBOOT");
    let files = IosSimulatorTimeZoneFiles::new(data.path());
    files.save(&record("Asia/Tokyo", None), &id).unwrap();
    let guest = Guest::new(None);

    environment(guest.clone(), &data).restore_time_zone(&id, "boot-2").await;

    assert!(guest.commands().contains(&["launchctl", "setenv", "TZ", "Asia/Tokyo"].map(str::to_owned).to_vec()));
    assert!(guest.kickstarted());
    assert_eq!(files.load(&id).unwrap(), Some(record("Asia/Tokyo", Some("boot-2"))));
}

#[tokio::test]
async fn the_same_boot_or_a_zone_already_in_place_restarts_nothing() {
    let data = TempDir::new().unwrap();
    let id = device("IOS-REGIONAL-SAME");
    let files = IosSimulatorTimeZoneFiles::new(data.path());

    files.save(&record("Asia/Tokyo", Some("boot-1")), &id).unwrap();
    let untouched = Guest::new(None);
    environment(untouched.clone(), &data).restore_time_zone(&id, "boot-1").await;
    assert!(untouched.commands().is_empty());

    files.save(&record("Asia/Tokyo", None), &id).unwrap();
    let in_place = Guest::new(Some("Asia/Tokyo"));
    environment(in_place.clone(), &data).restore_time_zone(&id, "boot-1").await;
    assert_eq!(in_place.commands(), [["launchctl", "getenv", "TZ"].map(str::to_owned).to_vec()]);
    assert_eq!(files.load(&id).unwrap(), Some(record("Asia/Tokyo", Some("boot-1"))));
}

#[tokio::test]
async fn a_silent_nonzero_getenv_reads_as_unset_and_one_with_output_is_an_error() {
    let data = TempDir::new().unwrap();
    let silent = Guest::new(None);
    silent.state.lock().unwrap().unset_getenv = (1, String::new());
    assert_eq!(environment(silent, &data).time_zone("U", None).await.unwrap(), None);
    let noisy = Guest::new(None);
    noisy.state.lock().unwrap().unset_getenv = (1, "device not booted".to_owned());
    environment(noisy, &data).time_zone("U", None).await.unwrap_err();
}

#[tokio::test]
async fn no_record_touches_nothing() {
    let data = TempDir::new().unwrap();
    let guest = Guest::new(None);
    environment(guest.clone(), &data).restore_time_zone(&device("IOS-REGIONAL-NONE"), "boot-1").await;
    assert!(guest.commands().is_empty());
}

#[test]
fn launchctl_print_gives_the_pid_only_while_the_job_runs() {
    let parse = IosSimulatorRegionalEnvironment::running_process_id;
    let running = "system/com.apple.SpringBoard = {\n\tstate = running\n\tpid = 4242\n}";
    assert_eq!(parse(running), Some(4242));
    let scheduled = "system/com.apple.SpringBoard = {\n\tstate = spawn scheduled\n\tpid = 4242\n}";
    assert_eq!(parse(scheduled), None);
}

#[derive(Default)]
struct RecordingStatusBar {
    events: Mutex<Vec<String>>,
    failing: AtomicBool,
}

impl RecordingStatusBar {
    fn events(&self) -> Vec<String> {
        self.events.lock().unwrap().clone()
    }
}

#[async_trait]
impl IosSimulatorStatusBarOverriding for RecordingStatusBar {
    async fn override_time(&self, text: &str, _: &str) -> TrailResult<()> {
        if self.failing.load(Ordering::SeqCst) {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "not booted"));
        }
        self.events.lock().unwrap().push(text.to_owned());
        Ok(())
    }

    async fn clear_time(&self, _: &str) -> TrailResult<()> {
        self.events.lock().unwrap().push("clear".to_owned());
        Ok(())
    }
}

fn clock(data: &TempDir, bar: &Arc<RecordingStatusBar>, now: &Arc<Mutex<SystemTime>>) -> IosSimulatorStatusBarClock {
    let now = now.clone();
    IosSimulatorStatusBarClock::with_dependencies(
        data.path(),
        bar.clone(),
        Arc::new(move || *now.lock().unwrap()),
        Tz::UTC,
    )
}

#[test]
fn the_devices_wall_clock_time_is_placed_in_the_macs_zone() {
    let text = |date, zone, host| IosSimulatorStatusBarClock::text(at(date), zone, host);
    assert_eq!(text(EVENING, "UTC", Tz::UTC), "2026-12-24T21:41:00.000Z");
    assert_eq!(text(EVENING, "Asia/Tokyo", Tz::UTC), "2026-12-25T06:41:00.000Z");
    // Tokyo 06:41 on a Mac in São Paulo: 06:41-03:00, drawn "06:41".
    assert_eq!(text(EVENING, "Asia/Tokyo", Tz::America__Sao_Paulo), "2026-12-25T09:41:00.000Z");
    // Minute 00, which the text form refuses.
    assert_eq!(text(1_798_146_000, "UTC", Tz::UTC), "2026-12-24T21:00:00.000Z");
}

#[test]
fn the_shown_time_moves_with_the_macs_clock_from_when_it_was_set() {
    let record =
        IosSimulatorStatusBarTimeRecord { custom_time: at(EVENING), set_at: at(1_000), time_zone: "UTC".to_owned() };
    assert_eq!(record.shown_time(at(1_090)), at(EVENING + 90));
}

#[test]
fn the_record_counts_its_dates_from_2001() {
    let record = IosSimulatorStatusBarTimeRecord {
        custom_time: at(978_307_260),
        set_at: at(978_307_200),
        time_zone: "UTC".to_owned(),
    };
    let json = serde_json::to_string(&record).unwrap();
    assert_eq!(json, r#"{"customTime":60.0,"setAt":0.0,"timeZone":"UTC"}"#);
    assert_eq!(serde_json::from_str::<IosSimulatorStatusBarTimeRecord>(&json).unwrap(), record);
}

#[test]
fn the_next_tick_lands_on_the_shown_times_next_minute() {
    assert_eq!(IosSimulatorStatusBarClock::seconds_to_next_minute(at(EVENING)), 60.0);
    assert_eq!(IosSimulatorStatusBarClock::seconds_to_next_minute(at(EVENING + 45)), 15.0);
}

#[tokio::test]
async fn a_tick_draws_the_time_the_bar_is_at_now() {
    let data = TempDir::new().unwrap();
    let id = device("IOS-STATUS-BAR-TICK");
    let bar = Arc::new(RecordingStatusBar::default());
    let now = Arc::new(Mutex::new(at(1_000)));
    let clock = clock(&data, &bar, &now);
    clock.set(at(EVENING), "UTC", &id, 1).await.unwrap();
    *now.lock().unwrap() = at(1_120);
    clock.tick(&id).await.unwrap();
    assert_eq!(bar.events(), ["2026-12-24T21:41:00.000Z", "2026-12-24T21:43:00.000Z"]);
    clock.suspend(&id, 1);
}

#[tokio::test]
async fn a_session_opening_draws_the_time_and_only_its_own_close_stops_the_loop() {
    let data = TempDir::new().unwrap();
    let id = device("IOS-STATUS-BAR-GEN");
    let bar = Arc::new(RecordingStatusBar::default());
    let now = Arc::new(Mutex::new(SystemTime::now()));
    let first = clock(&data, &bar, &now);

    first.resume(&id, 1).await;
    assert!(bar.events().is_empty());
    assert!(!first.is_ticking(&id));

    first.set(at(EVENING), "UTC", &id, 1).await.unwrap();
    // A new process (daemon restart) reads the record from disk.
    let restarted = clock(&data, &bar, &now);
    restarted.resume(&id, 2).await;
    assert_eq!(bar.events().len(), 2);
    assert!(restarted.is_ticking(&id));

    restarted.suspend(&id, 1);
    assert!(restarted.is_ticking(&id));
    restarted.suspend(&id, 2);
    assert!(!restarted.is_ticking(&id));
    first.suspend(&id, 1);
}

#[tokio::test]
async fn a_device_that_does_not_take_the_time_keeps_the_record_and_does_not_tick() {
    let data = TempDir::new().unwrap();
    let id = device("IOS-STATUS-BAR-FAIL");
    let bar = Arc::new(RecordingStatusBar::default());
    let now = Arc::new(Mutex::new(SystemTime::now()));
    let clock = clock(&data, &bar, &now);
    clock.set(at(EVENING), "UTC", &id, 1).await.unwrap();
    clock.suspend(&id, 1);

    bar.failing.store(true, Ordering::SeqCst);
    clock.resume(&id, 2).await;
    assert!(!clock.is_ticking(&id));
    assert!(clock.shown_time(&id).is_some());
}
