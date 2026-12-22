use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_base::{Buffering, DeviceId, event_stream};
use trail_daemon_services::{DaemonVideoSpeechRecorder, ReadScreenReaderSpeech, WriteScreenVideoEvent};
use trail_runtime::{ScreenVideoEvent, ScreenVideoEventKind, ScreenVideoSpeech, ScreenVideoSpeechOrigin};
use trail_tools::{
    ScreenReaderSpeechMark, ScreenReaderSpeechResult, ScreenReaderUtterance, ScreenReaderUtteranceOrigin,
};

fn zero() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_700_000_000)
}

/// Seconds from the video's first instant.
fn at(seconds: f64) -> SystemTime {
    if seconds < 0.0 { zero() - Duration::from_secs_f64(-seconds) } else { zero() + Duration::from_secs_f64(seconds) }
}

/// The device's journal as the recorder reads it again, and the timeline it writes.
#[derive(Default, Clone)]
struct Device {
    journal: Arc<Mutex<Vec<ScreenReaderUtterance>>>,
    written: Arc<Mutex<Vec<ScreenVideoEvent>>>,
}

impl Device {
    fn set(&self, utterances: &[ScreenReaderUtterance]) {
        *self.journal.lock().unwrap() = utterances.to_vec();
    }

    fn recorder(&self) -> DaemonVideoSpeechRecorder {
        let journal = self.journal.clone();
        let read: ReadScreenReaderSpeech = Arc::new(move |since| {
            let all = journal.lock().unwrap().clone();
            Box::pin(async move {
                let next = all.last().map_or(ScreenReaderSpeechMark::new(0), |utterance| utterance.mark);
                Ok(ScreenReaderSpeechResult {
                    device_id: DeviceId::parse("ios-simulator:test").unwrap(),
                    session_id: "s".to_owned(),
                    generation: 1,
                    utterances: all
                        .into_iter()
                        .filter(|utterance| since.is_none_or(|since| utterance.mark > since))
                        .collect(),
                    next,
                })
            })
        });
        let written = self.written.clone();
        let write: WriteScreenVideoEvent = Arc::new(move |event| written.lock().unwrap().push(event));
        DaemonVideoSpeechRecorder::new(zero(), read, write)
    }

    fn events(&self) -> Vec<ScreenVideoEvent> {
        self.written.lock().unwrap().clone()
    }

    fn texts(&self) -> Vec<String> {
        self.events().into_iter().filter_map(|event| event.speech).map(|speech| speech.text).collect()
    }

    fn times(&self) -> Vec<u64> {
        self.events().iter().map(|event| event.t).collect()
    }

    fn ends(&self) -> Vec<u64> {
        self.events().into_iter().filter_map(|event| event.speech?.end_t).collect()
    }
}

fn phrase(text: &str, mark: u64, asked: f64) -> ScreenReaderUtterance {
    let mut utterance = ScreenReaderUtterance::new(text, at(asked), ScreenReaderSpeechMark::new(mark));
    utterance.origin = Some(ScreenReaderUtteranceOrigin::Element);
    utterance
}

trait Timing {
    fn group(self, group: &str) -> Self;
    fn started(self, seconds: f64) -> Self;
    fn ended(self, seconds: f64) -> Self;
    fn interrupted(self, interrupted: bool) -> Self;
}

impl Timing for ScreenReaderUtterance {
    fn group(mut self, group: &str) -> Self {
        self.group = Some(group.to_owned());
        self
    }

    fn started(mut self, seconds: f64) -> Self {
        self.started_at = Some(at(seconds));
        self
    }

    fn ended(mut self, seconds: f64) -> Self {
        self.ended_at = Some(at(seconds));
        self
    }

    fn interrupted(mut self, interrupted: bool) -> Self {
        self.interrupted = Some(interrupted);
        self
    }
}

#[tokio::test]
async fn a_phrase_waits_for_its_timing_then_is_written_once_at_the_time_the_voice_began_it() {
    let device = Device::default();
    let recorder = device.recorder();
    let asked = phrase("Settings", 1, 1.0).group("r1");
    device.set(std::slice::from_ref(&asked));
    recorder.take(vec![asked]).await;
    assert!(device.events().is_empty());

    device.set(&[phrase("Settings", 1, 1.0).group("r1").started(1.2)]);
    recorder.take(Vec::new()).await;
    assert!(device.events().is_empty());

    device.set(&[phrase("Settings", 1, 1.0).group("r1").started(1.2).ended(1.9).interrupted(false)]);
    recorder.take(Vec::new()).await;
    recorder.take(Vec::new()).await;

    let mut expected = ScreenVideoEvent::new(1_200_000_000, ScreenVideoEventKind::Speech);
    expected.speech = Some(ScreenVideoSpeech {
        text: "Settings".to_owned(),
        end_t: Some(1_900_000_000),
        interrupted: Some(false),
        group: Some("r1".to_owned()),
        origin: Some(ScreenVideoSpeechOrigin::Element),
    });
    assert_eq!(device.events(), [expected]);
}

#[tokio::test]
async fn a_phrase_dropped_before_the_voice_began_it_is_never_written() {
    let device = Device::default();
    let recorder = device.recorder();
    let first = phrase("Old", 1, 0.5).group("r1");
    let second = phrase("New", 2, 0.6).group("r2").started(0.61);
    device.set(&[first.clone(), second.clone()]);
    recorder.take(vec![first, second]).await;

    device.set(&[
        phrase("Old", 1, 0.5).group("r1").interrupted(true),
        phrase("New", 2, 0.6).group("r2").started(0.61).ended(1.0).interrupted(false),
    ]);
    recorder.take(Vec::new()).await;

    assert_eq!(device.texts(), ["New"]);
}

#[tokio::test]
async fn a_first_and_only_phrase_dropped_while_queued_creates_no_caption() {
    let device = Device::default();
    let recorder = device.recorder();
    let dropped = phrase("Old", 1, 0.5).interrupted(true);
    device.set(std::slice::from_ref(&dropped));
    recorder.take(vec![dropped]).await;

    assert_eq!(recorder.finish(false).await, 0);
    assert!(device.events().is_empty());
}

#[tokio::test]
async fn a_device_that_tells_no_timing_writes_a_phrase_when_the_next_piece_of_feedback_comes() {
    let device = Device::default();
    let recorder = device.recorder();
    let first = phrase("OK", 1, 2.0).group("g1");
    let role = phrase("Button", 2, 2.0).group("g1");
    device.set(&[first.clone(), role.clone()]);
    recorder.take(vec![first.clone(), role.clone()]).await;
    assert!(device.events().is_empty());

    let next = phrase("Cancel", 3, 3.0).group("g2");
    device.set(&[first, role, next.clone()]);
    recorder.take(vec![next]).await;

    assert_eq!(device.times(), [2_000_000_000, 2_000_000_000]);
    assert!(device.ends().is_empty());
}

#[tokio::test]
async fn stopping_writes_what_is_still_waiting_and_what_the_follower_had_not_delivered_yet() {
    let device = Device::default();
    let recorder = device.recorder();
    let saying = phrase("Long text", 1, 1.0).started(1.0);
    device.set(std::slice::from_ref(&saying));
    recorder.take(vec![saying.clone()]).await;
    device.set(&[saying, phrase("Last", 2, 4.0).started(4.0)]);

    recorder.finish(false).await;

    assert_eq!(device.texts(), ["Long text", "Last"]);
}

#[tokio::test]
async fn a_journal_that_starts_over_mid_video_goes_on_being_recorded() {
    let device = Device::default();
    let recorder = device.recorder();
    let before = phrase("Before", 40, 1.0).started(1.0).ended(2.0).interrupted(false);
    // Being said when the connection was lost: nobody tells its end any more.
    let cut = phrase("Lost", 41, 3.0).started(3.0);
    device.set(&[before.clone(), cut.clone()]);
    recorder.take(vec![before, cut]).await;

    let after = phrase("After", 1, 9.0).started(9.0).ended(10.0).interrupted(false);
    device.set(std::slice::from_ref(&after));
    recorder.take(vec![after]).await;

    assert_eq!(device.texts(), ["Before", "Lost", "After"]);
    assert_eq!(device.times(), [1_000_000_000, 3_000_000_000, 9_000_000_000]);
    assert_eq!(recorder.finish(false).await, 3);
}

#[tokio::test]
async fn a_video_closed_while_its_device_is_away_keeps_what_was_said_without_reading_the_device() {
    let device = Device::default();
    let recorder = device.recorder();
    let saying = phrase("Saying", 1, 1.0).started(1.0);
    device.set(std::slice::from_ref(&saying));
    recorder.take(vec![saying.clone()]).await;
    // Only a read would find this one.
    device.set(&[saying, phrase("Unread", 2, 2.0).started(2.0)]);

    assert_eq!(recorder.finish(true).await, 1);
    assert_eq!(device.texts(), ["Saying"]);
}

#[tokio::test]
async fn a_recorder_stopped_before_it_started_following_never_follows() {
    let device = Device::default();
    let recorder = device.recorder();
    recorder.finish(false).await;
    let (_sender, batches) = event_stream(Buffering::Unbounded);

    assert!(!recorder.start(batches));
}

#[tokio::test]
async fn speech_before_the_video_began_starts_at_its_first_instant() {
    let device = Device::default();
    let recorder = device.recorder();
    let early = phrase("Early", 1, -1.0).started(-0.5).ended(0.4).interrupted(false);
    device.set(std::slice::from_ref(&early));

    recorder.take(vec![early]).await;

    assert_eq!(device.times(), [0]);
    assert_eq!(device.ends(), [400_000_000]);
}
