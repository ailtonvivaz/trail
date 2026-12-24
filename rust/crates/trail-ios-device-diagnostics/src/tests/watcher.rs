use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_application::InstalledApplication;
use trail_base::{Buffering, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_diagnostics::{CrashDiscovery, CrashEvidence, CrashProcessExit, CrashProcessStart};
use trail_ios_device_contracts::*;

use super::support::*;
use crate::{
    IosDeviceCrashConfiguration, IosDeviceCrashCursorStore, IosDeviceCrashWatch, IosDeviceCrashWatcher,
    IosDeviceDiagnosticsProvider, MemoryIosDeviceCrashCursorStore,
};

const UDID: &str = "00008130-001C";

fn crash_report(incident: &str, pid: u32, bug_type: &str) -> Vec<u8> {
    let header =
        format!(r#"{{"bug_type":"{bug_type}","incident_id":"{incident}","timestamp":"2026-11-26 10:00:00.00 -0300"}}"#);
    let payload = format!(
        concat!(
            r#"{{"bug_type":"{bug_type}","incident":"{incident}","pid":{pid},"procName":"Example","#,
            r#" "captureTime":"2026-11-26 10:00:01.00 -0300","#,
            r#" "bundleInfo":{{"CFBundleIdentifier":"com.example.app"}},"#,
            r#" "exception":{{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"}}}}"#
        ),
        bug_type = bug_type,
        incident = incident,
        pid = pid,
    );
    format!("{header}\n{payload}").into_bytes()
}

struct Options {
    first_history_limit: usize,
    under_test: Option<&'static str>,
    minimum_rescan_interval: Duration,
    application_changes: Option<EventStream<()>>,
    selection_changes: Option<EventStream<()>>,
    selected: Option<Arc<Mutex<Option<String>>>>,
    refresh_cues: Option<EventStream<()>>,
    inventory_changes: Option<EventStream<()>>,
    bundle_path: &'static str,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            first_history_limit: 50,
            under_test: Some("com.example.app"),
            minimum_rescan_interval: Duration::ZERO,
            application_changes: None,
            selection_changes: None,
            selected: None,
            refresh_cues: None,
            inventory_changes: None,
            bundle_path: EXAMPLE_APP_PATH,
        }
    }
}

struct Harness {
    device: FakeDevice,
    cursors: Arc<MemoryIosDeviceCrashCursorStore>,
    starts: IosDeviceProcessStartSignal,
    clock: TestClock,
    /// Every pause the watcher asked for, in order.
    pauses: Arc<Mutex<Vec<Duration>>>,
    exits: Arc<IosDeviceExpectedExits>,
    events: EventStream<TrailResult<CrashEvidence>>,
    watcher: Arc<IosDeviceCrashWatcher>,
    _directory: tempfile::TempDir,
}

fn configuration(
    directory: &std::path::Path,
    cursors: Arc<MemoryIosDeviceCrashCursorStore>,
) -> IosDeviceCrashConfiguration {
    let mut configuration = IosDeviceCrashConfiguration::new(directory.join("reports"));
    configuration.cursors = cursors;
    configuration.report_read_delays = vec![Duration::ZERO];
    configuration.discovery_debounce = Duration::ZERO;
    configuration.minimum_rescan_interval = Duration::ZERO;
    configuration
}

fn example_application(bundle_path: &str) -> InstalledApplication {
    InstalledApplication::new(
        "com.example.app".to_owned(),
        "Example".to_owned(),
        false,
        Some(bundle_path.to_owned()),
        None,
        None,
    )
    .unwrap()
}

fn signal() -> (EventSender<()>, EventStream<()>) {
    event_stream(Buffering::Unbounded)
}

impl Harness {
    fn new(options: Options) -> Self {
        let device = FakeDevice::default();
        let cursors = Arc::new(MemoryIosDeviceCrashCursorStore::new());
        let starts = IosDeviceProcessStartSignal::new();
        let clock = TestClock::new(at(1_800_000_000));
        let pauses = Arc::new(Mutex::new(Vec::new()));
        // On the watcher's clock: an exit is judged "asked for" against the time it is stamped with.
        let exits = Arc::new(IosDeviceExpectedExits::new(clock.closure()));
        let directory = tempfile::tempdir().unwrap();
        let (sender, events) = event_stream(Buffering::Unbounded);
        let mut configuration = configuration(directory.path(), cursors.clone());
        configuration.first_history_limit = options.first_history_limit;
        configuration.minimum_rescan_interval = options.minimum_rescan_interval;
        let mut watch = IosDeviceCrashWatch::new(UDID, Arc::new(device.clone()), configuration, sender);
        watch.expected_exits = exits.clone();
        watch.applications = vec![example_application(options.bundle_path)];
        watch.process_starts = Some(starts.subscribe());
        watch.application_changes = options.application_changes;
        watch.selection_changes = options.selection_changes;
        watch.refresh_cues = options.refresh_cues;
        watch.inventory_changes = options.inventory_changes;
        let (selected, under_test) = (options.selected, options.under_test);
        watch.selected_application = Arc::new(move || {
            let chosen = selected.as_ref().and_then(|selected| selected.lock().unwrap().clone());
            let chosen = chosen.or_else(|| under_test.map(str::to_owned));
            Box::pin(async move { chosen })
        });
        watch.now = clock.closure();
        let log = pauses.clone();
        watch.pause = Arc::new(move |duration| {
            log.lock().unwrap().push(duration);
            Box::pin(async {})
        });
        let watcher = IosDeviceCrashWatcher::new(watch);
        Self { device, cursors, starts, clock, pauses, exits, events, watcher, _directory: directory }
    }

    fn running(&self, processes: &[(u32, &str)]) {
        let processes = processes.iter().map(|(pid, executable)| process(*pid, executable)).collect();
        self.device.script(|script| script.processes = processes);
    }

    fn started_by_an_action(&self) {
        self.starts.fire(IosDeviceProcessStart::new(None, None, None));
    }

    fn put(&self, name: &str, data: Vec<u8>) {
        self.device.script(|script| script.files.insert(name.to_owned(), data));
    }

    fn channels(&self) -> Vec<Arc<FakeChannel>> {
        self.device.record(|record| record.termination_channels.clone())
    }

    /// Waits for `count` events, never longer than five seconds: a missing one fails the test.
    async fn next(&mut self, count: usize) -> Vec<CrashEvidence> {
        let events = &mut self.events;
        tokio::time::timeout(Duration::from_secs(5), async {
            let mut received = Vec::new();
            while received.len() < count {
                received.push(events.next().await.expect("the watch ended").unwrap());
            }
            received
        })
        .await
        .unwrap_or_else(|_| panic!("timed out waiting for {count} event(s)"))
    }

    /// What is left once the watch is stopped.
    async fn remaining(&mut self) -> Vec<CrashEvidence> {
        self.watcher.stop();
        let mut rest = Vec::new();
        while let Some(evidence) = self.events.next().await {
            rest.push(evidence.unwrap());
        }
        rest
    }

    async fn next_start(&mut self) -> CrashProcessStart {
        match self.next(1).await.remove(0) {
            CrashEvidence::ProcessStarted(start) => start,
            other => panic!("expected ProcessStarted, got {other:?}"),
        }
    }

    async fn next_exit(&mut self) -> CrashProcessExit {
        match self.next(1).await.remove(0) {
            CrashEvidence::ProcessExited(exit) => exit,
            other => panic!("expected ProcessExited, got {other:?}"),
        }
    }

    async fn next_report(&mut self) -> (String, CrashDiscovery) {
        match self.next(1).await.remove(0) {
            CrashEvidence::SystemReport(report, discovery) => (report.system_report_id.clone(), discovery),
            other => panic!("expected a report, got {other:?}"),
        }
    }
}

#[tokio::test]
async fn segmentation_fault_is_a_fatal_exit_and_then_a_live_report() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    assert_eq!(harness.device.watched_pids(), [412]);
    harness.put("Example-2026-11-26-100001.ips", crash_report("AAA", 412, "309"));
    harness.device.terminate(412, 11, true);

    let exit = harness.next_exit().await;
    assert_eq!(exit.pid, 412);
    assert_eq!(exit.application_id.as_deref(), Some("com.example.app"));
    assert_eq!(exit.terminating_signal, Some(11));
    assert_eq!(exit.core_dump_created, Some(true));
    assert_eq!(harness.next_report().await, ("AAA".to_owned(), CrashDiscovery::Live));
}

#[tokio::test]
async fn kill_with_no_report_is_a_plain_exit() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    let lists_at_start = harness.device.record(|record| record.list_calls);
    harness.device.terminate(412, 9, false);

    assert_eq!(harness.next_exit().await.terminating_signal, Some(9));
    // The bounded wait looked once and found nothing new.
    assert!(eventually(|| harness.device.record(|record| record.list_calls) > lists_at_start).await);
    assert!(harness.remaining().await.is_empty());
}

#[tokio::test]
async fn kill_with_a_new_report_is_the_exit_and_then_the_report() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    harness.put("Example-2026-11-26-100001.ips", crash_report("KKK", 412, "309"));
    harness.device.terminate(412, 9, false);

    harness.next_exit().await;
    assert_eq!(harness.next_report().await.0, "KKK");
}

#[tokio::test]
async fn an_exit_trail_asked_for_is_no_evidence() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    harness.exits.will_terminate("com.example.app");
    let lists_before = harness.device.record(|record| record.list_calls);
    harness.device.terminate(412, 9, false);
    // Wait for the termination to be handled before the relaunched pid is read.
    assert!(eventually(|| harness.channels().first().is_some_and(|channel| channel.is_closed())).await);

    // The first thing the watch says afterwards is the new process: nothing came before it.
    harness.running(&[(500, EXAMPLE_EXECUTABLE)]);
    harness.started_by_an_action();
    assert_eq!(harness.next_start().await.pid, 500);
    assert!(harness.remaining().await.is_empty());
    assert_eq!(harness.device.record(|record| record.list_calls), lists_before);
}

#[tokio::test]
async fn an_app_that_dies_right_after_trail_relaunched_it_is_evidence() {
    let relaunched = |pid| IosDeviceProcessStart::new(Some("com.example.app".to_owned()), pid, None);
    // The launch answers with the new process, or the next reading finds it.
    for launched in [Some(500), None] {
        let mut harness = Harness::new(Options::default());
        harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
        harness.watcher.start().await.unwrap();
        harness.exits.will_terminate("com.example.app");
        harness.device.terminate(412, 9, false);
        assert!(eventually(|| harness.channels().first().is_some_and(|channel| channel.is_closed())).await);

        harness.clock.advance(1);
        harness.running(&[(500, EXAMPLE_EXECUTABLE)]);
        harness.starts.fire(relaunched(launched));
        assert_eq!(harness.next_start().await.pid, 500);
        assert!(eventually(|| harness.device.watched_pids().contains(&500)).await);
        harness.device.terminate(500, 5, false);
        let exit = harness.next_exit().await;
        assert_eq!((exit.pid, exit.terminating_signal), (500, Some(5)));
    }
}

#[tokio::test]
async fn a_lock_change_cue_reads_the_processes_again() {
    let (cue, cues) = signal();
    let mut harness = Harness::new(Options { refresh_cues: Some(cues), ..Options::default() });
    harness.watcher.start().await.unwrap();
    harness.running(&[(800, EXAMPLE_EXECUTABLE)]);
    cue.send(());
    assert_eq!(harness.next_start().await.pid, 800);
}

#[test]
fn only_a_fatal_signal_or_a_core_dump_is_crash_like() {
    let ended = |signal, core, code| IosDeviceProcessTermination {
        pid: 1,
        terminating_signal: signal,
        was_core_dump_created: core,
        exit_code: code,
    };
    assert!(IosDeviceCrashWatcher::is_crash_like(&ended(Some(11), None, None)));
    assert!(IosDeviceCrashWatcher::is_crash_like(&ended(Some(6), None, None)));
    assert!(IosDeviceCrashWatcher::is_crash_like(&ended(Some(9), Some(true), None)));
    assert!(!IosDeviceCrashWatcher::is_crash_like(&ended(Some(9), None, None)));
    assert!(!IosDeviceCrashWatcher::is_crash_like(&ended(Some(15), None, None)));
    assert!(!IosDeviceCrashWatcher::is_crash_like(&ended(None, None, Some(0))));
}

#[tokio::test]
async fn an_app_that_appears_after_trail_acted_is_started_then_watched() {
    let mut harness = Harness::new(Options::default());
    harness.watcher.start().await.unwrap();
    assert!(harness.device.watched_pids().is_empty());
    harness.running(&[(700, EXAMPLE_EXECUTABLE)]);
    harness.started_by_an_action();

    assert_eq!(harness.next_start().await.pid, 700);
    assert!(eventually(|| harness.device.watched_pids() == [700]).await);
    harness.device.terminate(700, 11, false);
    assert_eq!(harness.next_exit().await.pid, 700);
}

#[tokio::test]
async fn with_no_event_the_process_list_is_never_read_again() {
    let harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    let reads = harness.device.record(|record| record.process_reads);
    harness.clock.advance(10 * 60);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(harness.device.record(|record| record.process_reads), reads);

    harness.started_by_an_action();
    assert!(eventually(|| harness.device.record(|record| record.process_reads) == reads + 1).await);
}

#[tokio::test]
async fn the_fifth_process_opens_no_channel() {
    let harness = Harness::new(Options::default());
    let processes: Vec<(u32, &str)> = (100..105).map(|pid| (pid, EXAMPLE_EXECUTABLE)).collect();
    harness.running(&processes);
    harness.watcher.start().await.unwrap();
    assert_eq!(harness.channels().len(), 4);
    assert!(!harness.device.watched_pids().contains(&100));
}

#[tokio::test]
async fn an_app_neither_under_test_nor_opened_by_trail_gets_no_channel() {
    let harness = Harness::new(Options { under_test: None, ..Options::default() });
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    assert!(harness.channels().is_empty());
}

#[tokio::test]
async fn a_launch_with_its_pid_is_watched_without_reading_the_process_list() {
    let mut harness = Harness::new(Options { under_test: None, ..Options::default() });
    harness.watcher.start().await.unwrap();
    let reads = harness.device.record(|record| record.process_reads);
    harness.starts.fire(IosDeviceProcessStart::new(
        Some("com.example.app".to_owned()),
        Some(600),
        Some("Example".to_owned()),
    ));
    let start = harness.next_start().await;
    assert_eq!(start.pid, 600);
    assert_eq!(start.process_name, "Example");
    assert!(eventually(|| harness.device.watched_pids() == [600]).await);
    assert_eq!(harness.device.record(|record| record.process_reads), reads);
}

#[tokio::test]
async fn selecting_an_app_that_runs_gives_it_a_monitor_without_reading_the_list() {
    let (selection, selection_changes) = signal();
    let chosen = Arc::new(Mutex::new(None));
    let harness = Harness::new(Options {
        under_test: None,
        selection_changes: Some(selection_changes),
        selected: Some(chosen.clone()),
        ..Options::default()
    });
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    assert!(harness.channels().is_empty());
    let reads = harness.device.record(|record| record.process_reads);
    *chosen.lock().unwrap() = Some("com.example.app".to_owned());
    selection.send(());
    assert!(eventually(|| harness.device.watched_pids() == [412]).await);
    assert_eq!(harness.device.record(|record| record.process_reads), reads);
}

#[tokio::test]
async fn a_change_of_application_processes_reads_the_list_again() {
    let (change, application_changes) = signal();
    let mut harness = Harness::new(Options { application_changes: Some(application_changes), ..Options::default() });
    harness.watcher.start().await.unwrap();
    harness.running(&[(640, EXAMPLE_EXECUTABLE)]);
    change.send(());
    assert_eq!(harness.next_start().await.pid, 640);
}

#[tokio::test]
async fn two_readings_are_at_least_the_minimum_interval_apart() {
    let mut harness = Harness::new(Options { minimum_rescan_interval: Duration::from_secs(15), ..Options::default() });
    harness.watcher.start().await.unwrap();
    harness.clock.advance(5);
    harness.running(&[(650, EXAMPLE_EXECUTABLE)]);
    harness.started_by_an_action();
    harness.next_start().await;
    // The watch waited the 10 s left of the interval (on its own clock) before reading.
    assert!(harness.pauses.lock().unwrap().contains(&Duration::from_secs(10)));
}

#[tokio::test]
async fn a_percent_encoded_process_url_matches_a_bundle_path_with_spaces() {
    let mut harness = Harness::new(Options {
        bundle_path: "/private/var/containers/Bundle/Application/ABC/Trail Sample.app",
        ..Options::default()
    });
    harness.watcher.start().await.unwrap();
    harness
        .running(&[(900, "file:///private/var/containers/Bundle/Application/ABC/Trail%20Sample.app/Trail%20Sample")]);
    harness.started_by_an_action();
    let start = harness.next_start().await;
    assert_eq!(start.pid, 900);
    assert_eq!(start.process_name, "Trail Sample");
}

#[tokio::test]
async fn at_the_cap_a_process_trail_opened_takes_the_slot_of_the_lowest_ranked() {
    let harness = Harness::new(Options::default());
    let mut processes: Vec<(u32, &str)> = (100..104).map(|pid| (pid, EXAMPLE_EXECUTABLE)).collect();
    harness.running(&processes);
    harness.watcher.start().await.unwrap();
    assert_eq!(harness.channels().len(), 4);

    processes.push((200, EXAMPLE_EXECUTABLE));
    harness.running(&processes);
    harness.started_by_an_action();
    assert!(eventually(|| harness.device.watched_pids().contains(&200)).await);
    assert_eq!(harness.channels().len(), 5);
    assert!(eventually(|| harness.channels().iter().filter(|channel| channel.is_closed()).count() == 1).await);
}

#[tokio::test]
async fn a_dropped_channel_is_reopened_once_and_the_watch_lives_on() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    harness.device.drop_channel(412);
    assert!(eventually(|| harness.channels().len() == 2).await);
    harness.device.drop_channel(412);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(harness.channels().len(), 2);

    // Still alive: a new app is seen.
    harness.running(&[(412, EXAMPLE_EXECUTABLE), (413, EXAMPLE_EXECUTABLE)]);
    harness.started_by_an_action();
    assert_eq!(harness.next_start().await.pid, 413);
}

#[tokio::test]
async fn stopping_closes_every_channel() {
    let harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE), (413, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    harness.watcher.stop();
    assert!(eventually(|| harness.channels().iter().all(|channel| channel.is_closed())).await);
}

#[tokio::test]
async fn processes_running_when_the_watch_began_are_the_baseline() {
    let mut harness = Harness::new(Options::default());
    harness.running(&[(412, EXAMPLE_EXECUTABLE)]);
    harness.watcher.start().await.unwrap();
    harness.running(&[(412, EXAMPLE_EXECUTABLE), (9, "/usr/libexec/other")]);
    harness.watcher.scan().await.unwrap();
    assert!(harness.remaining().await.is_empty());
}

#[tokio::test]
async fn a_report_that_is_not_a_process_crash_yields_nothing() {
    let harness = Harness::new(Options::default());
    harness.put("JetsamEvent-2026-11-26-100002.ips", crash_report("BBB", 1, "298"));
    let reports = harness.watcher.emit_new_reports(CrashDiscovery::Live).await.unwrap();
    assert!(reports.is_empty());
}

#[tokio::test]
async fn history_reads_only_names_newer_than_the_cursor_and_moves_it() {
    let harness = Harness::new(Options::default());
    harness.cursors.save("2026-11-26-100001", UDID);
    harness.put("Example-2026-11-26-100000.ips", crash_report("OLD", 1, "309"));
    harness.put("Example-2026-11-26-100001.ips", crash_report("EDGE", 2, "309"));
    harness.put("Example-2026-11-26-100005.ips", crash_report("NEW2", 4, "309"));
    harness.put("Example-2026-11-26-100003.ips", crash_report("NEW1", 3, "309"));

    let reports = harness.watcher.history().await.unwrap();
    let mut pulled = harness.device.record(|record| record.pulled.clone());
    pulled.sort();
    assert_eq!(pulled, ["Example-2026-11-26-100003.ips", "Example-2026-11-26-100005.ips"]);
    let ids: BTreeSet<&str> = reports.iter().map(|report| report.system_report_id.as_str()).collect();
    assert_eq!(ids, BTreeSet::from(["NEW1", "NEW2"]));
    assert_eq!(harness.cursors.cursor(UDID).as_deref(), Some("2026-11-26-100005"));
}

#[tokio::test]
async fn with_no_cursor_history_reads_only_the_newest_few() {
    let harness = Harness::new(Options { first_history_limit: 2, ..Options::default() });
    for second in 10..=14 {
        harness
            .put(&format!("Example-2026-11-26-1000{second}.ips"), crash_report(&format!("R{second}"), second, "309"));
    }
    let reports = harness.watcher.history().await.unwrap();
    let ids: BTreeSet<&str> = reports.iter().map(|report| report.system_report_id.as_str()).collect();
    assert_eq!(ids, BTreeSet::from(["R13", "R14"]));
    assert_eq!(harness.cursors.cursor(UDID).as_deref(), Some("2026-11-26-100014"));
}

#[test]
fn the_stamp_of_a_report_name() {
    let stamp = Some("2026-11-26-100001".to_owned());
    assert_eq!(IosDeviceCrashWatcher::stamp("Example-2026-11-26-100001.ips"), stamp);
    assert_eq!(IosDeviceCrashWatcher::stamp("Example-2026-11-26-100001-extra.ips"), stamp);
    assert_eq!(IosDeviceCrashWatcher::stamp("Retired.ips"), None);
}

#[tokio::test]
async fn an_inventory_cue_reloads_the_installed_apps() {
    let (inventory, inventory_changes) = signal();
    let mut harness = Harness::new(Options { inventory_changes: Some(inventory_changes), ..Options::default() });
    harness.watcher.start().await.unwrap();
    assert_eq!(harness.device.record(|record| record.installed_apps_reads), 0);

    let updated = "/private/var/containers/Bundle/Application/Z/Example.app";
    let new = "/private/var/containers/Bundle/Application/Y/Other.app";
    harness.device.script(|script| {
        script.apps = vec![
            IosDeviceInstalledApp::new("com.example.app", "Example", updated),
            IosDeviceInstalledApp::new("com.example.other", "Other", new),
        ];
    });
    harness.running(&[(801, &format!("file://{updated}/Example")), (802, &format!("file://{new}/Other"))]);
    inventory.send(());

    let started: BTreeSet<String> = harness
        .next(2)
        .await
        .into_iter()
        .filter_map(|event| match event {
            CrashEvidence::ProcessStarted(start) => start.application_id,
            _ => None,
        })
        .collect();
    assert_eq!(started, BTreeSet::from(["com.example.app".to_owned(), "com.example.other".to_owned()]));
    assert_eq!(harness.device.record(|record| record.installed_apps_reads), 1);
    // Only the app under test gets a channel; the other app is tracked by the re-readings.
    assert!(eventually(|| harness.device.watched_pids() == [801]).await);
}

#[tokio::test]
async fn a_failed_reload_keeps_scanning_with_the_known_apps() {
    let (inventory, inventory_changes) = signal();
    let mut harness = Harness::new(Options { inventory_changes: Some(inventory_changes), ..Options::default() });
    harness.watcher.start().await.unwrap();
    harness.device.script(|script| {
        script.installed_apps_failure = Some(IosDeviceServiceFailure::Timeout("installd busy".into()));
    });
    harness.running(&[(803, EXAMPLE_EXECUTABLE)]);
    inventory.send(());

    let start = harness.next_start().await;
    assert_eq!(start.pid, 803);
    assert_eq!(start.application_id.as_deref(), Some("com.example.app"));
    assert_eq!(harness.device.record(|record| record.installed_apps_reads), 1);
}

struct FailingInventoryCrashConnection {
    device: FakeDevice,
    locks: Mutex<Option<EventStream<()>>>,
}

#[async_trait]
impl IosDeviceCrashConnection for FailingInventoryCrashConnection {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.device.clone()))
    }

    fn expected_exits(&self) -> Arc<IosDeviceExpectedExits> {
        Arc::new(IosDeviceExpectedExits::default())
    }

    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(self.locks.lock().unwrap().take().expect("borrowed once"))
    }

    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No inventory channel."))
    }
}

#[tokio::test]
async fn without_the_inventory_signal_the_lock_cues_still_work() {
    let (lock, locks) = signal();
    let device = FakeDevice::default();
    let connection =
        Arc::new(FailingInventoryCrashConnection { device: device.clone(), locks: Mutex::new(Some(locks)) });
    let tools = IosDeviceDiagnosticsProvider::borrow_crash_tools(connection, &device_id()).await.unwrap();
    assert!(tools.inventory_changes.is_none());

    let directory = tempfile::tempdir().unwrap();
    let (sender, mut events) = event_stream(Buffering::Unbounded);
    let cursors = Arc::new(MemoryIosDeviceCrashCursorStore::new());
    let mut watch = IosDeviceCrashWatch::new(UDID, tools.services, configuration(directory.path(), cursors), sender);
    watch.expected_exits = tools.exits;
    watch.applications = vec![example_application(EXAMPLE_APP_PATH)];
    watch.process_starts = Some(tools.process_starts);
    watch.application_changes = Some(tools.application_changes);
    watch.refresh_cues = Some(tools.lock_changes);
    watch.inventory_changes = tools.inventory_changes;
    watch.selected_application = tools.selected_application;
    watch.pause = Arc::new(|_| Box::pin(async {}));
    let watcher = IosDeviceCrashWatcher::new(watch);
    watcher.start().await.unwrap();
    device.script(|script| script.processes = vec![process(805, EXAMPLE_EXECUTABLE)]);
    lock.send(());

    let started = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let CrashEvidence::ProcessStarted(start) = events.next().await.expect("the watch ended").unwrap() {
                break start;
            }
        }
    })
    .await
    .unwrap();
    watcher.stop();
    assert_eq!(started.pid, 805);
    assert_eq!(started.application_id.as_deref(), Some("com.example.app"));
}
