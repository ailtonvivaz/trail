use crate::support;

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use support::{BASE, FakeSubscription, avcc, chunk, duration_seconds, sample_count, time, unit};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    PlatformScreenVideoRecording, ScreenPixelSize, ScreenVideoContinuation, ScreenVideoEvent, ScreenVideoEventKind,
    ScreenVideoRequest, ScreenVideoSound, ScreenVideoSoundUnavailableReason,
};
use trail_screen_recording::{EncodedScreenVideoRecorder, EncodedScreenVideoStart};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamTerminal};

use ScreenStreamChunkKind::{Configuration, Delta, Keyframe};

const SIZE: (i64, i64) = (160, 96);

struct Start<'a> {
    directory: &'a Path,
    subscription: Arc<FakeSubscription>,
    clock: SharedClock,
    continuing: Option<Arc<dyn ScreenVideoContinuation>>,
    continuable: bool,
    sound: bool,
}

impl<'a> Start<'a> {
    fn new(directory: &'a Path, subscription: &Arc<FakeSubscription>, clock: &Arc<FakeRuntimeClock>) -> Self {
        Self {
            directory,
            subscription: subscription.clone(),
            clock: clock.clone(),
            continuing: None,
            continuable: false,
            sound: false,
        }
    }

    async fn run(self) -> TrailResult<Arc<EncodedScreenVideoRecorder>> {
        let mut request = ScreenVideoRequest::new(self.directory, self.sound);
        request.continuing = self.continuing;
        let mut start = EncodedScreenVideoStart::new(request, self.subscription, self.clock);
        start.continuable = self.continuable;
        start.startup_timeout = Duration::from_secs(5);
        EncodedScreenVideoRecorder::start(start).await
    }
}

fn timeline(directory: &Path) -> Vec<ScreenVideoEvent> {
    std::fs::read_to_string(directory.join(ScreenVideoRequest::TIMELINE_FILENAME))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

fn segment_files(events: &[ScreenVideoEvent]) -> Vec<String> {
    events.iter().filter(|e| e.kind == ScreenVideoEventKind::Segment).filter_map(|e| e.file.clone()).collect()
}

async fn ending(recorder: &EncodedScreenVideoRecorder) -> Option<TrailError> {
    recorder.unexpected_termination().unwrap().await
}

#[tokio::test]
async fn starts_at_the_first_paired_sync_point_and_writes_one_segment() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(8, 1, BASE);

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(8));
    let media = recorder.stop().await;

    assert_eq!(recorder.stop().await, media);
    assert_eq!(media.segments.len(), 1);
    let segment = &media.segments[0];
    assert_eq!((segment.panel.as_str(), segment.file.as_str()), ("panel-0", "panel-0/0001.mp4"));
    assert_eq!((segment.codec.as_str(), segment.frames, segment.start_nanoseconds), ("h264", 8, 0));
    assert_eq!(media.duration_nanoseconds, time(8) - BASE);
    assert_eq!(media.sound, ScreenVideoSound::Off);
    assert_eq!(media.still_stretches, Some(Vec::new()));
    assert!(stream.cancel_count() >= 1);
    assert_eq!(ending(&recorder).await, None);

    let file = std::fs::read(directory.path().join(&segment.file)).unwrap();
    assert_eq!(sample_count(&file), 8);
    assert_eq!(segment.byte_count, file.len() as u64);
    assert!((duration_seconds(&file) - 0.264).abs() < 0.001);
    // The samples are the stream's own bytes, back to back.
    let data = support::find(&file, &["mdat"]).unwrap();
    let expected: Vec<u8> = (0..8).flat_map(|index| unit(index).to_vec()).collect();
    assert_eq!(data, expected);

    let events = timeline(directory.path());
    let opened = events.iter().find(|e| e.kind == ScreenVideoEventKind::Segment).unwrap();
    assert_eq!((opened.t, opened.pixel_size), (0, Some(ScreenPixelSize::new(160, 96).unwrap())));
    let geometries: Vec<_> = events.iter().filter(|e| e.kind == ScreenVideoEventKind::Geometry).collect();
    assert_eq!(geometries.len(), 1);
    assert_eq!((geometries[0].t, geometries[0].upright_quarter_turns), (0, Some(0)));
}

/// A device that sends pictures all the time sends a still screen too, and nobody compared them.
#[tokio::test]
async fn pictures_that_are_not_changes_leave_the_still_stretches_unknown() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(8, 1, BASE);
    let request = ScreenVideoRequest::new(directory.path(), false);
    let mut start = EncodedScreenVideoStart::new(request, stream.clone(), clock.clone());
    start.pictures_are_changes = false;

    let recorder = EncodedScreenVideoRecorder::start(start).await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(8));

    let media = recorder.stop().await;
    assert_eq!(media.segments[0].frames, 8);
    assert_eq!(media.still_stretches, None);
}

#[tokio::test]
async fn ignores_what_comes_before_a_configuration_and_keyframe_of_one_epoch() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push(chunk(Delta, 1, time(0), unit(1), SIZE));
    stream.push(chunk(Keyframe, 1, time(1), unit(0), SIZE));
    stream.push(chunk(Configuration, 2, time(2), avcc(160, 96), SIZE));
    stream.push(chunk(Keyframe, 1, time(3), unit(0), SIZE));
    stream.push(chunk(Keyframe, 2, time(4), unit(0), SIZE));
    stream.push(chunk(Delta, 2, time(5), unit(1), SIZE));
    stream.push(chunk(Delta, 2, time(6), unit(2), SIZE));

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(7));
    let media = recorder.stop().await;

    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [3]);
    assert_eq!(media.duration_nanoseconds, time(7) - time(4));
    assert_eq!(timeline(directory.path())[0].t, 0);
}

#[tokio::test]
async fn a_new_configuration_opens_the_next_segment() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(4, 1, time(0));
    stream.push(chunk(Configuration, 2, time(10), avcc(192, 112), (192, 112)));
    for index in 0..3 {
        let kind = if index == 0 { Keyframe } else { Delta };
        stream.push(chunk(kind, 2, time(10 + index), unit(index), (192, 112)));
    }

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(14));
    let media = recorder.stop().await;

    let files: Vec<_> = media.segments.iter().map(|s| s.file.clone()).collect();
    assert_eq!(files, ["panel-0/0001.mp4", "panel-0/0002.mp4"]);
    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [4, 3]);
    assert_eq!(media.segments[1].start_nanoseconds, time(10) - BASE);
    assert_eq!(media.segments[1].pixel_size, ScreenPixelSize::new(192, 112).unwrap());
    assert_eq!(segment_files(&timeline(directory.path())), files);
}

#[tokio::test]
async fn a_changed_visible_size_opens_the_next_segment() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(2, 1, time(0));
    stream.push(chunk(Configuration, 2, time(5), avcc(160, 96), SIZE));
    stream.push(chunk(Keyframe, 2, time(5), unit(0), (160, 90)));

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(6));
    let media = recorder.stop().await;

    assert_eq!(media.segments.len(), 2);
    assert_eq!(media.segments[1].pixel_size, ScreenPixelSize::new(160, 90).unwrap());
}

#[tokio::test]
async fn the_same_configuration_of_a_new_epoch_keeps_one_segment() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(2, 1, time(0));
    stream.push_stream(2, 2, time(2));
    // A late delta of the old epoch is dropped.
    stream.push(chunk(Delta, 1, time(4), unit(2), SIZE));

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;
    clock.advance_to(time(5));
    let media = recorder.stop().await;

    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [4]);
    assert_eq!(segment_files(&timeline(directory.path())).len(), 1);
}

#[tokio::test]
async fn a_stream_that_ends_by_itself_closes_the_segment_and_says_why() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(BASE)));
    stream.push_stream(4, 1, time(0));
    stream.finish();

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();

    assert_eq!(ending(&recorder).await.unwrap().code, TrailErrorCode::HostTransportUnavailable);
    assert!(stream.cancel_count() >= 1);
    let media = recorder.stop().await;
    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [4]);
    let file = std::fs::read(directory.path().join(&media.segments[0].file)).unwrap();
    assert_eq!(sample_count(&file), 4);
}

#[tokio::test]
async fn a_subscriber_failure_ends_the_recording_with_that_error() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(time(2))));
    stream.push_stream(2, 1, time(0));
    stream.fail(ScreenStreamTerminal::subscriber_failure(TrailError::new(
        TrailErrorCode::ProtocolMismatch,
        "Subscriber fell behind.",
    )));

    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();

    assert_eq!(ending(&recorder).await.unwrap().code, TrailErrorCode::ProtocolMismatch);
    assert_eq!(recorder.stop().await.segments[0].frames, 2);
}

#[tokio::test]
async fn a_held_recording_goes_on_in_the_next_session_on_one_clock() {
    let directory = tempfile::tempdir().unwrap();
    let clock = Arc::new(FakeRuntimeClock::new(BASE));
    let lost = FakeSubscription::new();
    lost.push_stream(4, 1, BASE);
    let mut start = Start::new(directory.path(), &lost, &clock);
    (start.sound, start.continuable) = (true, true);
    let first = start.run().await.unwrap();
    lost.wait_until_idle().await;
    clock.advance_to(BASE + 1_000_000_000);

    let held = first.clone().suspend().await.unwrap().unwrap();
    assert_eq!(held.end_nanoseconds(), 1_000_000_000);
    assert_eq!(ending(&first).await, None);
    assert!(!held.timeline().is_closed());

    // The next Session's stream starts its epochs over, 3 s later.
    let back = FakeSubscription::new();
    back.push_stream(4, 1, BASE + 4_000_000_000);
    let mut start = Start::new(directory.path(), &back, &clock);
    (start.sound, start.continuable, start.continuing) = (true, true, Some(held.clone()));
    let second = start.run().await.unwrap();
    assert_eq!(second.start_nanoseconds(), 4_000_000_000);
    back.wait_until_idle().await;
    clock.advance_to(BASE + 5_000_000_000);
    let media = second.stop().await;

    let files: Vec<_> = media.segments.iter().map(|s| s.file.clone()).collect();
    assert_eq!(files, ["panel-0/0001.mp4", "panel-0/0002.mp4"]);
    assert_eq!(media.segments.iter().map(|s| s.start_nanoseconds).collect::<Vec<_>>(), [0, 4_000_000_000]);
    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [4, 4]);
    assert_eq!(media.duration_nanoseconds, 5_000_000_000);
    assert_eq!(media.sound, ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed));
    assert!(held.timeline().is_closed());
    assert_eq!(segment_files(&timeline(directory.path())), files);
    // The second segment lasts from the video's zero to its end, empty until its first picture.
    let file = std::fs::read(directory.path().join(&files[1])).unwrap();
    assert!((duration_seconds(&file) - 5.0).abs() < 0.001);
}

#[tokio::test]
async fn a_continuable_recording_whose_stream_ends_is_held_until_stopped() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(time(3))));
    stream.push_stream(3, 1, BASE);
    stream.finish();
    let mut start = Start::new(directory.path(), &stream, &clock);
    start.continuable = true;
    let recorder = start.run().await.unwrap();

    assert_eq!(ending(&recorder).await.unwrap().code, TrailErrorCode::HostTransportUnavailable);
    let held = recorder.clone().suspend().await.unwrap().unwrap();
    assert!(!held.timeline().is_closed());

    let media = recorder.stop().await;
    assert_eq!(media.segments.iter().map(|s| s.frames).collect::<Vec<_>>(), [3]);
    assert_eq!(held.finish().await, media);
    assert!(held.timeline().is_closed());
}

#[tokio::test]
async fn a_recording_that_cannot_continue_is_stopped_when_its_session_ends() {
    let directory = tempfile::tempdir().unwrap();
    let (stream, clock) = (FakeSubscription::new(), Arc::new(FakeRuntimeClock::new(time(3))));
    stream.push_stream(3, 1, BASE);
    let recorder = Start::new(directory.path(), &stream, &clock).run().await.unwrap();
    stream.wait_until_idle().await;

    assert!(recorder.clone().suspend().await.unwrap().is_none());
    assert_eq!(recorder.stop().await.segments[0].frames, 3);
}

#[tokio::test]
async fn a_start_without_a_keyframe_times_out_and_leaves_nothing() {
    let directory = tempfile::tempdir().unwrap();
    let stream = FakeSubscription::new();
    let detached = Arc::new(AtomicUsize::new(0));
    let detaching = detached.clone();
    let mut start = EncodedScreenVideoStart::new(
        ScreenVideoRequest::new(directory.path(), false),
        stream.clone(),
        ContinuousRuntimeClock::shared(),
    );
    start.startup_timeout = Duration::from_millis(50);
    start.on_detach = Some(Box::new(move || {
        Box::pin(async move {
            detaching.fetch_add(1, Ordering::SeqCst);
        })
    }));
    let error = EncodedScreenVideoRecorder::start(start).await.err().unwrap();

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert_eq!(detached.load(Ordering::SeqCst), 1);
    assert!(stream.cancel_count() >= 1);
    assert!(!directory.path().join(ScreenVideoRequest::TIMELINE_FILENAME).exists());
}
