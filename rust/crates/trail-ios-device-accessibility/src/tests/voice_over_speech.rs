//! The VoiceOver speech and cursor reader over the `vot` log stream. Fakes only.

use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_ios_device_contracts::*;
use trail_ios_shared::{IosSignalBroadcast, VoiceOverPhrase};

use crate::testing::FakeDeviceServices;
use crate::*;

const VOT_PATH: &str = "/private/var/containers/Bundle/Application/ABC/VoiceOverTouch.app/vot";
const SPEECH_LINE: &str = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'";
const CURSOR_LINE: &str = "Will set element: VOTElement 0x7c { <AXUIElement: 0x7d> } Camera, not_determined {{26, 244}, {288, 49}} com.example.app";

/// When the pushed lines were written, by the device's clock.
const LINE_TIME: Duration = Duration::from_secs(1_700_000_000);

#[derive(Default)]
struct Channel {
    closes: AtomicUsize,
}

#[async_trait]
impl IosDeviceChannel for Channel {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        self.closes.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

/// The device's log service: records the pid filter of every open and lets the test push events.
#[derive(Default)]
struct FakeLogs {
    pids: Mutex<Vec<Option<u32>>>,
    handlers: Mutex<Vec<IosDeviceChannelEventHandler>>,
    channels: Mutex<Vec<Arc<Channel>>>,
}

impl FakeLogs {
    fn pids(&self) -> Vec<Option<u32>> {
        self.pids.lock().unwrap().clone()
    }

    fn first_close_count(&self) -> usize {
        self.channels.lock().unwrap()[0].closes.load(Ordering::SeqCst)
    }

    /// What the generation's thread does: an event to the most recent stream.
    fn send(&self, event: IosDeviceChannelEvent) {
        let handler = self.handlers.lock().unwrap().last().cloned().unwrap();
        handler(event);
    }

    fn push(&self, messages: &[&str]) {
        self.push_at(LINE_TIME, messages);
    }

    /// Lines the device wrote at `written`, by its own clock.
    fn push_at(&self, written: Duration, messages: &[&str]) {
        let entries = messages
            .iter()
            .map(|message| IosDeviceLogEntry {
                pid: 100,
                thread_id: 0,
                timestamp_micros: written.as_micros() as i64,
                level: "info".into(),
                process: "vot".into(),
                process_path: String::new(),
                image: String::new(),
                subsystem: None,
                category: None,
                message: (*message).to_owned(),
                truncated: false,
            })
            .collect();
        let batch = IosDeviceLogBatch { entries, dropped: 0, malformed: 0 };
        self.send(IosDeviceChannelEvent::Element(serde_json::to_vec(&batch).unwrap()));
    }
}

#[async_trait]
impl IosDeviceLogServices for FakeLogs {
    async fn open_log_stream(
        &self,
        pid: Option<u32>,
        lines: IosDeviceLogLines,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        assert_eq!(lines, IosDeviceLogLines::All, "VoiceOver says what it reads in debug lines");
        let channel = Arc::new(Channel::default());
        self.pids.lock().unwrap().push(pid);
        self.handlers.lock().unwrap().push(events);
        self.channels.lock().unwrap().push(channel.clone());
        Ok(channel)
    }

    async fn write_log_archive(&self, _: SystemTime, _: u64, _: &Path) -> Result<i64, IosDeviceServiceFailure> {
        Ok(0)
    }
}

struct Rig {
    switches: Arc<IosSignalBroadcast>,
    speech: IosDeviceVoiceOverSpeech,
    services: Arc<FakeDeviceServices>,
    logs: Arc<FakeLogs>,
    /// This computer's time since 1970.
    now: Arc<Mutex<Duration>>,
}

fn rig(processes: Vec<IosDeviceProcess>) -> Rig {
    let services = Arc::new(FakeDeviceServices::with_processes(processes));
    let logs = Arc::new(FakeLogs::default());
    let switches = Arc::new(IosSignalBroadcast::new());
    let now = Arc::new(Mutex::new(LINE_TIME));
    let (listing, logging, switching, clock) = (services.clone(), logs.clone(), switches.clone(), now.clone());
    let speech = IosDeviceVoiceOverSpeech::new(
        "test-device",
        Arc::new(move || Ok(listing.clone() as Arc<dyn IosDeviceServices>)),
        Arc::new(move || Ok(logging.clone() as Arc<dyn IosDeviceLogServices>)),
        Arc::new(move || {
            let stream = switching.subscribe();
            async move { stream }.boxed()
        }),
        Arc::new(move || UNIX_EPOCH + *clock.lock().unwrap()),
    );
    Rig { switches, speech, services, logs, now }
}

fn process(pid: u32, executable: &str) -> IosDeviceProcess {
    IosDeviceProcess { pid, executable: Some(executable.to_owned()) }
}

fn vot() -> IosDeviceProcess {
    process(4242, VOT_PATH)
}

fn launchd() -> IosDeviceProcess {
    process(1, "/sbin/launchd")
}

fn failure(reason: IosDeviceVoiceOverSpeechFailureReason) -> Result<(), IosDeviceVoiceOverSpeechFailure> {
    Err(IosDeviceVoiceOverSpeechFailure::new(reason))
}

/// The stream is consumed on another task: waits (bounded) for what the reader has to show.
async fn eventually(condition: impl Fn() -> bool) -> bool {
    for _ in 0..400 {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    false
}

#[tokio::test]
async fn start_finds_the_vot_process_and_opens_the_stream_filtered_by_its_pid() {
    let rig = rig(vec![launchd(), process(77, "/Applications/Other.app/vot"), vot()]);
    rig.speech.start().await.unwrap();
    rig.speech.start().await.unwrap();
    assert_eq!(rig.logs.pids(), [Some(4242)]);
    let (phrases, next) = rig.speech.speech(None);
    assert!(phrases.is_empty());
    assert_eq!(next, 0);
    assert!(rig.speech.cursor().is_none());
    rig.speech.close().await;
    assert_eq!(rig.logs.first_close_count(), 1);
}

#[tokio::test]
async fn two_speech_batches_become_phrases_with_increasing_marks() {
    let rig = rig(vec![vot()]);
    rig.speech.start().await.unwrap();
    rig.logs.push(&[SPEECH_LINE]);
    assert!(eventually(|| rig.speech.speech(None).0.len() == 2).await);
    rig.logs.push(&["SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Button, it's on'"]);
    assert!(eventually(|| rig.speech.speech(None).0.len() == 3).await);

    let (phrases, next) = rig.speech.speech(None);
    let time = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
    assert_eq!(
        phrases,
        [
            VoiceOverPhrase::new("Sound", time, 1, 1),
            VoiceOverPhrase::new("Heading", time, 2, 1),
            VoiceOverPhrase::new("Button, it's on", time, 3, 2),
        ]
    );
    assert_eq!(next, 3);
    rig.speech.close().await;
}

#[tokio::test]
async fn an_ended_stream_signals_and_the_next_start_reopens_it_with_a_fresh_pid() {
    let rig = rig(vec![vot()]);
    rig.speech.start().await.unwrap();
    let mut changes = rig.speech.changes();
    rig.logs.send(IosDeviceChannelEvent::Ended(None));
    changes.next().await;

    rig.services.script.lock().unwrap().processes = vec![process(9001, VOT_PATH)];
    rig.speech.start().await.unwrap();
    assert_eq!(rig.logs.pids(), [Some(4242), Some(9001)]);

    rig.logs.push(&[SPEECH_LINE]);
    assert!(eventually(|| rig.speech.speech(None).0.len() == 2).await);
    rig.speech.close().await;
}

/// The device never ends the stream of a `vot` that exited: it only goes silent.
#[tokio::test]
async fn switching_voiceover_ends_the_silent_stream_and_the_next_start_reads_the_new_process() {
    let rig = rig(vec![vot()]);
    rig.speech.start().await.unwrap();
    rig.logs.push(&[SPEECH_LINE, CURSOR_LINE]);
    assert!(eventually(|| rig.speech.speech(None).0.len() == 2 && rig.speech.cursor().is_some()).await);
    let mut changes = rig.speech.changes();
    rig.switches.signal();
    changes.next().await;
    assert!(eventually(|| rig.logs.first_close_count() == 1).await);
    assert!(rig.speech.cursor().is_none(), "the cursor of a reader that is gone");

    rig.services.script.lock().unwrap().processes = vec![process(9001, VOT_PATH)];
    rig.speech.start().await.unwrap();
    assert_eq!(rig.logs.pids(), [Some(4242), Some(9001)]);
    rig.logs.push(&[SPEECH_LINE]);
    assert!(eventually(|| rig.speech.speech(None).0.len() == 4).await);
    rig.speech.close().await;
}

/// Closed after its `vot` is gone, the stream would stay held on the device.
#[tokio::test]
async fn the_stream_closes_before_trail_turns_voiceover_off_and_the_switch_ends_the_reading() {
    let rig = rig(vec![vot()]);
    rig.speech.release_before_off().await;
    rig.speech.start().await.unwrap();
    rig.logs.push(&[SPEECH_LINE, CURSOR_LINE]);
    assert!(eventually(|| rig.speech.cursor().is_some()).await);

    rig.speech.release_before_off().await;
    assert_eq!(rig.logs.first_close_count(), 1);
    rig.switches.signal();
    assert!(eventually(|| rig.speech.cursor().is_none()).await);
    assert_eq!(rig.logs.first_close_count(), 1);

    rig.services.script.lock().unwrap().processes = vec![process(9001, VOT_PATH)];
    rig.speech.start().await.unwrap();
    assert_eq!(rig.logs.pids(), [Some(4242), Some(9001)]);
    rig.speech.close().await;
}

#[tokio::test]
async fn without_a_vot_process_start_says_it_is_not_running() {
    let rig = rig(vec![launchd()]);
    assert_eq!(rig.speech.start().await, failure(IosDeviceVoiceOverSpeechFailureReason::VotNotRunning));
    assert!(rig.logs.pids().is_empty());
    // VoiceOver turned on afterwards: the next start finds it.
    rig.services.script.lock().unwrap().processes = vec![vot()];
    rig.speech.start().await.unwrap();
    assert_eq!(rig.logs.pids(), [Some(4242)]);
    rig.speech.close().await;
}

#[tokio::test]
async fn a_process_list_that_fails_is_a_failed_stream() {
    let rig = rig(vec![vot()]);
    rig.services.script.lock().unwrap().failure = Some(IosDeviceServiceFailure::Refused("no processes".into()));
    assert_eq!(
        rig.speech.start().await,
        failure(IosDeviceVoiceOverSpeechFailureReason::StreamFailed("no processes".into()))
    );
}

#[tokio::test]
async fn unrecognized_lines_before_any_recognized_one_make_the_format_unknown() {
    let rig = rig(vec![vot()]);
    rig.speech.start().await.unwrap();
    rig.logs.push(&["SEND req:[0x1] OutputRequest:"; 20]);
    for _ in 0..400 {
        if rig.speech.start().await.is_err() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(rig.speech.start().await, failure(IosDeviceVoiceOverSpeechFailureReason::FormatUnknown));
    assert!(rig.speech.speech(None).0.is_empty());
    assert!(rig.speech.cursor().is_none());
    assert!(eventually(|| rig.logs.first_close_count() == 1).await);
}

#[tokio::test]
async fn close_finishes_changes() {
    let rig = rig(vec![vot()]);
    let mut changes = rig.speech.changes();
    rig.speech.close().await;
    assert!(changes.next().await.is_none());
}

/// The times of what was heard, since the lines' own time by this computer's clock.
fn heard(rig: &Rig) -> Vec<i64> {
    let since = |time: SystemTime| {
        let time = time.duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        time - LINE_TIME.as_millis() as i64
    };
    rig.speech.speech(None).0.iter().map(|phrase| since(phrase.time)).collect()
}

#[tokio::test]
async fn what_is_heard_is_in_this_computers_time_whatever_the_devices_clock_says() {
    let milliseconds = Duration::from_millis;
    for (ahead, behind) in [(2_500, 0), (0, 90_000)] {
        let rig = rig(vec![vot()]);
        let device = |host: u64| LINE_TIME + milliseconds(host + ahead) - milliseconds(behind);
        rig.speech.start().await.unwrap();
        // The first line takes 400 ms to arrive, the second 20 ms: the second tells the clocks apart.
        *rig.now.lock().unwrap() = LINE_TIME + milliseconds(400);
        rig.logs.push_at(device(0), &[CURSOR_LINE, SPEECH_LINE]);
        assert!(eventually(|| rig.speech.speech(None).0.len() == 2).await);
        *rig.now.lock().unwrap() = LINE_TIME + milliseconds(1_020);
        rig.logs.push_at(device(1_000), &["SEND req:[0x7c6d113c61] OutputRequest:\nAction: 'Button'"]);
        assert!(eventually(|| rig.speech.speech(None).0.len() == 3).await);
        assert_eq!(heard(&rig), [20, 20, 1_020]);
        assert_eq!(rig.speech.cursor().unwrap().time, UNIX_EPOCH + LINE_TIME + milliseconds(20));
        rig.speech.close().await;
    }
}
