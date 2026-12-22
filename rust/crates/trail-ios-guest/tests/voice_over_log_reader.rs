//! The simulator's VoiceOver speech source: the `log stream` ndjson of the `vot` process fed to the
//! shared journal. Fakes only.
#![cfg(target_os = "macos")]

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::json;
use trail_base::{Buffering, ThrowingEventSender, TrailError, throwing_event_stream};
use trail_ios_guest::{
    IosSimulatorLogStream, IosSimulatorLogStreamLaunching, IosSimulatorVoiceOverLogDecoder,
    IosSimulatorVoiceOverLogReader,
};
use trail_ios_shared::{VoiceOverAnnouncement, VoiceOverLogEntry, VoiceOverOrigin};
use trail_ios_toolchain::SimulatorCommand;

const SPEECH: &str = "SEND req:[0x1] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'";
/// The simulator's note has a pid and no `processName`.
const ANNOUNCEMENT: &str =
    "VoiceOver Received note: Announcement. Data:{\n    data = \"Saved, all of it\";\n    pid = 812;\n}";
const HEADER: &str = "Filtering the log data using \"process == \\\"vot\\\"\"";

fn time() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_700_000_000)
}

/// One `log stream --style ndjson` line.
fn ndjson_at(message: &str, timestamp: &str) -> String {
    json!({
        "eventMessage": message, "timestamp": timestamp, "processImagePath": "/x/VoiceOverTouch.app/vot",
        "messageType": "Debug",
    })
    .to_string()
}

fn ndjson(message: &str) -> String {
    ndjson_at(message, "2023-11-14 22:13:20.000000+0000")
}

#[derive(Clone)]
struct FakeProcess {
    lines: ThrowingEventSender<String, TrailError>,
    stops: Arc<AtomicUsize>,
}

impl FakeProcess {
    fn push(&self, line: impl Into<String>) {
        self.lines.send(line.into());
    }
}

#[derive(Default)]
struct FakeLauncher {
    commands: Mutex<Vec<SimulatorCommand>>,
    processes: Mutex<Vec<FakeProcess>>,
    /// Prints `log stream`'s header as soon as it starts, like the real one once it streams.
    prints_header: bool,
}

impl FakeLauncher {
    fn launches(&self) -> usize {
        self.commands.lock().unwrap().len()
    }

    fn process(&self, index: usize) -> FakeProcess {
        self.processes.lock().unwrap()[index].clone()
    }
}

impl IosSimulatorLogStreamLaunching for FakeLauncher {
    fn launch(&self, command: SimulatorCommand) -> IosSimulatorLogStream {
        let (sender, lines) = throwing_event_stream(Buffering::Unbounded);
        let process = FakeProcess { lines: sender.clone(), stops: Arc::default() };
        if self.prints_header {
            process.push(HEADER);
        }
        self.commands.lock().unwrap().push(command);
        self.processes.lock().unwrap().push(process.clone());
        IosSimulatorLogStream::new(lines, move || {
            process.stops.fetch_add(1, Ordering::SeqCst);
            sender.finish();
        })
    }
}

fn reader(launcher: &Arc<FakeLauncher>, ready_wait: Duration) -> IosSimulatorVoiceOverLogReader {
    IosSimulatorVoiceOverLogReader::with_launcher("SIM-UDID", "/usr/bin/xcrun", launcher.clone(), ready_wait)
}

const SHORT: Duration = Duration::from_millis(20);

/// The pump runs on another task: waits (bounded) for what the journal has to show.
async fn eventually(condition: impl Fn() -> bool) -> bool {
    for _ in 0..400 {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    false
}

#[test]
fn the_decoder_reads_message_and_timestamp_and_skips_other_lines() {
    let mut decoder = IosSimulatorVoiceOverLogDecoder::default();
    assert_eq!(decoder.decode(HEADER), None);
    assert_eq!(decoder.decode(r#"{"timestamp":"2023-11-14 22:13:20.000000+0000"}"#), None);
    assert_eq!(decoder.decode("{broken"), None);
    assert_eq!(decoder.decode(&ndjson("hello\nworld")), Some(VoiceOverLogEntry::new("hello\nworld", time())));
    let with_offset = decoder.decode(&ndjson_at("x", "2023-11-14 19:13:20.500000-0300")).unwrap();
    assert_eq!(with_offset.time, time() + Duration::from_millis(500));
}

#[tokio::test]
async fn start_returns_once_log_stream_prints_its_header() {
    let launcher = Arc::new(FakeLauncher { prints_header: true, ..Default::default() });
    let reader = reader(&launcher, Duration::from_secs(30));
    let began = Instant::now();
    reader.start().await.unwrap();
    assert!(began.elapsed() < Duration::from_secs(5));
    reader.close().await;
}

#[tokio::test]
async fn start_spawns_log_stream_for_the_vot_process_once() {
    let launcher = Arc::new(FakeLauncher::default());
    let reader = reader(&launcher, SHORT);
    reader.start().await.unwrap();
    reader.start().await.unwrap();
    assert_eq!(launcher.launches(), 1);
    let command = launcher.commands.lock().unwrap()[0].clone();
    assert_eq!(command.executable, "/usr/bin/xcrun");
    assert_eq!(
        command.arguments,
        [
            "simctl",
            "spawn",
            "SIM-UDID",
            "log",
            "stream",
            "--level",
            "debug",
            "--style",
            "ndjson",
            "--predicate",
            "process == \"vot\"",
        ]
    );
    reader.close().await;
}

#[tokio::test]
async fn lines_become_phrases_and_an_announcement_in_order() {
    let launcher = Arc::new(FakeLauncher::default());
    let reader = reader(&launcher, SHORT);
    reader.start().await.unwrap();
    let process = launcher.process(0);
    process.push(HEADER);
    process.push(ndjson(ANNOUNCEMENT));
    process.push(ndjson(SPEECH));
    let journal = reader.journal().clone();
    assert!(eventually(|| journal.speech(None).0.len() == 2).await);
    let phrases = journal.speech(None).0;
    assert_eq!(phrases.iter().map(|phrase| phrase.text.as_str()).collect::<Vec<_>>(), ["Sound", "Heading"]);
    assert!(phrases.iter().all(|phrase| {
        phrase.origin == VoiceOverOrigin::Announcement && phrase.request == 1 && phrase.time == time()
    }));
    assert_eq!(
        journal.announcements(None).0,
        [VoiceOverAnnouncement {
            text: "Saved, all of it".to_owned(),
            time: time(),
            mark: 1,
            pid: Some(812),
            process_name: None,
        }]
    );
    reader.close().await;
}

#[tokio::test]
async fn a_process_that_ended_signals_and_the_next_start_spawns_again() {
    let launcher = Arc::new(FakeLauncher::default());
    let reader = reader(&launcher, SHORT);
    reader.start().await.unwrap();
    let journal = reader.journal().clone();
    let mut changes = journal.changes();
    launcher.process(0).push(ndjson(SPEECH));
    changes.next().await.unwrap();
    launcher.process(0).lines.finish();
    changes.next().await.unwrap();

    reader.start().await.unwrap();
    assert_eq!(launcher.launches(), 2);
    launcher.process(1).push(ndjson("SEND req:[0x1] OutputRequest:\nAction: 'More'"));
    assert!(eventually(|| journal.speech(None).0.len() == 3).await);
    assert_eq!(journal.speech(None).0.last().map(|phrase| phrase.mark), Some(3));
    reader.close().await;
}

#[tokio::test]
async fn close_ends_the_process_and_the_changes_and_a_later_start_fails() {
    let launcher = Arc::new(FakeLauncher::default());
    let reader = reader(&launcher, SHORT);
    reader.start().await.unwrap();
    let mut changes = reader.journal().changes();
    reader.close().await;
    assert_eq!(launcher.process(0).stops.load(Ordering::SeqCst), 1);
    assert_eq!(changes.next().await, None);
    reader.start().await.unwrap_err();
    assert_eq!(launcher.launches(), 1);
}

#[tokio::test]
async fn twenty_unrecognized_lines_end_the_process_and_start_refuses() {
    let launcher = Arc::new(FakeLauncher::default());
    let reader = reader(&launcher, SHORT);
    reader.start().await.unwrap();
    let process = launcher.process(0);
    for _ in 0..20 {
        process.push(ndjson("SEND req:[0x1] OutputRequest:"));
    }
    assert!(eventually(|| process.stops.load(Ordering::SeqCst) == 1).await);
    reader.start().await.unwrap_err();
    assert_eq!(launcher.launches(), 1);
    reader.close().await;
}
