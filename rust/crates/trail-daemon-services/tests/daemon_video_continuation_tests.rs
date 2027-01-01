use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, UNIX_EPOCH};

use async_trait::async_trait;
use tempfile::TempDir;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonCaptureDevice, DaemonCaptureFormat, DaemonCaptureInterruption, DaemonCaptureKind, DaemonCaptureManifest,
    DaemonCapturePhase, DaemonCaptureStore, DaemonCaptureWriter, DaemonVideoCaptureController, VideoCaptureSession,
    VideoCaptureSessions,
};
use trail_runtime::{
    MicrophoneEvent, PlatformScreenVideoRecording, ScreenVideo, ScreenVideoEnding, ScreenVideoRequest, ScreenVideoStop,
    ScreenVideoTermination, SessionClientKind, SessionOwnerRequest,
};
use trail_session::testing::{FakeScreenVideoDevice, FakeScreenVideoRecording};

const PART: u64 = FakeScreenVideoDevice::PART_NANOSECONDS;
const GAP: u64 = FakeScreenVideoDevice::GAP_NANOSECONDS;

fn device() -> DeviceId {
    DeviceId::parse("ios-simulator:video").unwrap()
}

fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Test, "record", "video.test", "record", None).unwrap()
}

/// Sessions on a fake screen: a recording whose stream fails ends its video as a retired Session
/// would, handing over what the next one needs.
struct Screen(Arc<FakeScreenVideoDevice>);

#[async_trait]
impl VideoCaptureSessions for Screen {
    async fn open_session(&self, _: &DeviceId, _: &SessionOwnerRequest) -> TrailResult<Arc<dyn VideoCaptureSession>> {
        Ok(Arc::new(Screen(self.0.clone())))
    }
}

#[async_trait]
impl VideoCaptureSession for Screen {
    async fn start_screen_video(&self, request: ScreenVideoRequest) -> TrailResult<ScreenVideo> {
        let recording: Arc<FakeScreenVideoRecording> = self.0.start(&request)?;
        let ending = Arc::new(ScreenVideoEnding::new());
        let watched = recording.clone();
        let ends = ending.clone();
        let failure = recording.unexpected_termination().unwrap();
        tokio::spawn(async move {
            if let Some(error) = failure.await {
                let continuation = watched.suspend().await.unwrap();
                ends.resolve(Some(ScreenVideoTermination { error, continuation }));
            }
        });
        let stopped = recording.clone();
        let ends = ending.clone();
        let stop: ScreenVideoStop = Arc::new(move || {
            let (recording, ending) = (stopped.clone(), ends.clone());
            Box::pin(async move {
                ending.resolve(None);
                recording.stop().await
            })
        });
        Ok(ScreenVideo {
            clip_id: "clip".to_owned(),
            device_id: device(),
            session_id: "session".to_owned(),
            generation: 1,
            timeline: recording.timeline(),
            start_nanoseconds: recording.start_nanoseconds(),
            ending,
            stop_operation: stop,
        })
    }

    async fn close(&self) {}
}

struct Fixture {
    screen: Arc<FakeScreenVideoDevice>,
    clock: Arc<FakeRuntimeClock>,
    store: DaemonCaptureStore,
    _folder: TempDir,
}

impl Fixture {
    fn new(continuable: bool) -> Self {
        let folder = TempDir::new().unwrap();
        let store = DaemonCaptureStore::new(folder.path().join("captures"), folder.path().join("exports"));
        Self {
            screen: Arc::new(FakeScreenVideoDevice::new(continuable)),
            clock: Arc::new(FakeRuntimeClock::new(0)),
            store,
            _folder: folder,
        }
    }

    async fn record(&self) -> (DaemonVideoCaptureController, String) {
        let controller = self.open(device(), Arc::new(Screen(self.screen.clone())), false).await.unwrap();
        let id = controller.capture_id().to_owned();
        (controller, id)
    }

    async fn open(
        &self,
        device_id: DeviceId,
        sessions: Arc<dyn VideoCaptureSessions>,
        sound: bool,
    ) -> TrailResult<DaemonVideoCaptureController> {
        let created_at = UNIX_EPOCH + Duration::from_secs(1_800_000_000);
        let (id, _) = self.store.make_package(created_at).unwrap();
        let manifest = DaemonCaptureManifest {
            format_version: DaemonCaptureFormat::CURRENT,
            writer: DaemonCaptureWriter { name: "Trail".to_owned(), version: "0.1.0".to_owned(), build: None },
            id,
            kind: DaemonCaptureKind::Video,
            title: None,
            created_at,
            device: DaemonCaptureDevice {
                id: Some(device_id.to_string()),
                platform: device_id.namespace().platform().as_str().to_owned(),
                kind: device_id.namespace().environment().as_str().to_owned(),
                name: None,
                os: None,
                foldable: false,
                hardware_model: None,
            },
            app: None,
            screen: None,
            image: None,
            video: None,
            fold: None,
            view: None,
            frame: None,
            preview: None,
        };
        DaemonVideoCaptureController::open(
            sessions,
            self.store.clone(),
            owner(),
            device_id,
            manifest,
            sound,
            self.clock.clone(),
        )
        .await
    }

    /// The Runner goes away under the recording.
    async fn lose_runner(&self, controller: &DaemonVideoCaptureController) -> ScreenVideoTermination {
        let recording = self.screen.recordings().pop().unwrap();
        recording.fail(TrailError::new(TrailErrorCode::RunnerUnavailable, "The Runner is gone."));
        controller.termination().await.unwrap()
    }

    fn stays_away(&self) {
        let away = TrailError::new(TrailErrorCode::DeviceNotReady, "Away.");
        self.screen.refuse(vec![away; 10]);
    }
}

fn physical() -> DeviceId {
    DeviceId::parse("ios-device:video").unwrap()
}

fn usb_switch() -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "The device is switching USB configurations.")
        .detail("reason", "cmio_usb_reconfiguration")
        .retryable(true)
}

/// The first lease retires, then the device is briefly absent before the next lease.
#[derive(Clone)]
struct ColdScreen {
    screen: Arc<FakeScreenVideoDevice>,
    opens: Arc<AtomicUsize>,
    closes: Arc<AtomicUsize>,
    sound: bool,
}

#[async_trait]
impl VideoCaptureSessions for ColdScreen {
    async fn open_session(
        &self,
        device: &DeviceId,
        requested: &SessionOwnerRequest,
    ) -> TrailResult<Arc<dyn VideoCaptureSession>> {
        assert_eq!(device, &physical());
        assert_eq!(requested, &owner());
        let attempt = self.opens.fetch_add(1, Ordering::SeqCst);
        if attempt == 1 {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "Reconnecting.").retryable(true));
        }
        Ok(Arc::new(self.clone()))
    }
}

#[async_trait]
impl VideoCaptureSession for ColdScreen {
    async fn start_screen_video(&self, request: ScreenVideoRequest) -> TrailResult<ScreenVideo> {
        assert_eq!(request.sound, self.sound);
        assert!(request.continuing.is_none());
        assert_eq!(std::fs::read_dir(&request.directory).unwrap().count(), 0);
        if self.opens.load(Ordering::SeqCst) == 1 {
            std::fs::write(request.directory.join("partial"), b"unfinished").unwrap();
            return Err(usb_switch());
        }
        Screen(self.screen.clone()).start_screen_video(request).await
    }

    async fn close(&self) {
        self.closes.fetch_add(1, Ordering::SeqCst);
    }
}

#[tokio::test]
async fn cold_video_reopens_after_cmio_with_the_same_owner_and_one_clean_recording() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    for sound in [false, true] {
        let fixture = Fixture::new(false);
        let sessions = Arc::new(ColdScreen {
            screen: fixture.screen.clone(),
            opens: Arc::default(),
            closes: Arc::default(),
            sound,
        });
        let mut opening = Box::pin(fixture.open(physical(), sessions.clone(), sound));
        for _ in 0..2 {
            assert!(futures_util::poll!(&mut opening).is_pending());
            assert_eq!(sessions.closes.load(Ordering::SeqCst), 1);
            fixture.clock.advance_by(250_000_000);
        }
        let std::task::Poll::Ready(Ok(controller)) = futures_util::poll!(&mut opening) else {
            panic!("the recording must start as soon as the device returns");
        };
        assert_eq!(sessions.opens.load(Ordering::SeqCst), 3);
        assert_eq!(fixture.screen.recordings().len(), 1);
        let video = controller.stop(false).await.manifest.video.unwrap();
        assert_eq!(video.interruptions, None);
        assert_eq!(video.segments.len(), 1);
        assert_eq!(sessions.closes.load(Ordering::SeqCst), 2);
    }
}

#[tokio::test]
async fn cold_video_only_retries_the_physical_cmio_open_and_never_replays_an_ambiguous_start() {
    let stale = TrailError::new(TrailErrorCode::SessionStale, "The lease ended during registration.").retryable(true);
    let denied = TrailError::new(TrailErrorCode::CapabilityUnavailable, "Camera access denied.");
    for (device, errors, pauses) in [
        (device(), vec![usb_switch()], 0),
        (DeviceId::parse("android-device:video").unwrap(), vec![usb_switch()], 0),
        (physical(), vec![usb_switch().retryable(false)], 0),
        (physical(), vec![stale.clone()], 0),
        (physical(), vec![usb_switch(), stale], 1),
        (physical(), vec![usb_switch(), denied], 1),
        (physical(), vec![usb_switch(); 33], 32),
    ] {
        let fixture = Fixture::new(false);
        let expected = errors.last().unwrap().clone();
        fixture.screen.refuse(errors);
        let mut opening = Box::pin(fixture.open(device, Arc::new(Screen(fixture.screen.clone())), true));
        for _ in 0..pauses {
            assert!(futures_util::poll!(&mut opening).is_pending());
            fixture.clock.advance_by(250_000_000);
        }
        let std::task::Poll::Ready(Err(error)) = futures_util::poll!(&mut opening) else {
            panic!("the video must return the last failure without another attempt");
        };
        assert_eq!(error, expected);
        assert!(fixture.screen.recordings().is_empty());
    }
}

fn resume(
    controller: &DaemonVideoCaptureController,
    termination: ScreenVideoTermination,
) -> tokio::task::JoinHandle<bool> {
    let controller = controller.clone();
    tokio::spawn(async move { controller.resume(termination).await })
}

fn lost(duration: Option<u64>) -> DaemonCaptureInterruption {
    DaemonCaptureInterruption {
        start_nanoseconds: PART,
        duration_nanoseconds: duration,
        code: "runner_unavailable".to_owned(),
    }
}

#[tokio::test]
async fn a_video_goes_on_in_the_next_session_in_the_same_package_and_stops_whole() {
    let fixture = Fixture::new(true);
    let (controller, id) = fixture.record().await;

    let termination = fixture.lose_runner(&controller).await;
    assert!(controller.resume(termination).await);
    assert_eq!(controller.status().phase, DaemonCapturePhase::Recording);
    // Already on disk: a daemon that dies now does not hide the stretch.
    let written = fixture.store.manifest(&id).unwrap().unwrap().video.unwrap();
    assert_eq!(written.interruptions.map(|list| list.len()), Some(1));

    let status = controller.stop(false).await;

    assert_eq!(status.phase, DaemonCapturePhase::Ready);
    let video = status.manifest.video.unwrap();
    let files: Vec<_> = video.segments.iter().map(|segment| segment.file.as_str()).collect();
    assert_eq!(files, ["video/panel-0/1.mp4", "video/panel-0/2.mp4"]);
    assert_eq!(video.duration_nanoseconds, Some(2 * PART + GAP));
    assert_eq!(video.interruptions, Some(vec![lost(Some(GAP))]));
    assert_eq!(fixture.store.manifest(&id).unwrap().unwrap().video.unwrap().segments, video.segments);
}

#[tokio::test]
async fn it_tries_again_while_the_device_is_not_back_yet() {
    let fixture = Fixture::new(true);
    let (controller, _) = fixture.record().await;
    fixture.screen.refuse([TrailError::new(TrailErrorCode::RunnerUnavailable, "Not yet.")]);

    let termination = fixture.lose_runner(&controller).await;
    let resuming = resume(&controller, termination);
    fixture.clock.wait_for_pending_sleeps(1).await;
    fixture.clock.advance_by(1_000_000_000);

    assert!(resuming.await.unwrap());
    assert_eq!(controller.stop(false).await.manifest.video.unwrap().segments.len(), 2);
}

#[tokio::test]
async fn a_device_that_does_not_come_back_in_time_interrupts_the_video_which_keeps_what_it_has() {
    let fixture = Fixture::new(true);
    let (controller, _) = fixture.record().await;
    fixture.stays_away();

    let termination = fixture.lose_runner(&controller).await;
    let resuming = resume(&controller, termination);
    fixture.clock.wait_for_pending_sleeps(1).await;
    fixture.clock.advance_by(29_500_000_000);

    assert!(!resuming.await.unwrap());
    let status = controller.stop(true).await;
    assert_eq!(status.phase, DaemonCapturePhase::Interrupted);
    let video = status.manifest.video.unwrap();
    assert_eq!(video.segments.len(), 1);
    assert_eq!(video.duration_nanoseconds, Some(PART));
    assert_eq!(video.interruptions, Some(vec![lost(None)]));
}

#[tokio::test]
async fn stopping_a_video_while_its_device_is_away_closes_it_as_interrupted_at_once() {
    let fixture = Fixture::new(true);
    let (controller, _) = fixture.record().await;
    fixture.stays_away();

    let termination = fixture.lose_runner(&controller).await;
    let resuming = resume(&controller, termination);
    fixture.clock.wait_for_pending_sleeps(1).await;

    let status = controller.stop(false).await;

    assert!(!resuming.await.unwrap());
    assert_eq!(status.phase, DaemonCapturePhase::Interrupted);
    assert_eq!(status.manifest.video.unwrap().segments.len(), 1);
    assert!(controller.termination().await.is_none());
}

#[tokio::test]
async fn two_stops_at_once_close_the_video_once() {
    let fixture = Fixture::new(true);
    let (controller, _) = fixture.record().await;
    fixture.stays_away();

    let termination = fixture.lose_runner(&controller).await;
    let resuming = resume(&controller, termination);
    fixture.clock.wait_for_pending_sleeps(1).await;

    let (first, second) = tokio::join!(controller.stop(false), controller.stop(true));

    assert!(!resuming.await.unwrap());
    assert_eq!(first.manifest, second.manifest);
    assert_eq!(first.manifest.video.unwrap().interruptions.map(|list| list.len()), Some(1));
}

#[tokio::test]
async fn a_provider_that_cannot_continue_a_video_leaves_it_interrupted_never_ready() {
    let fixture = Fixture::new(false);
    let (controller, _) = fixture.record().await;

    let termination = fixture.lose_runner(&controller).await;
    assert_eq!(termination.error.code, TrailErrorCode::RunnerUnavailable);
    assert!(!controller.resume(termination).await);
    let status = controller.stop(true).await;

    assert_eq!(status.phase, DaemonCapturePhase::Interrupted);
    assert_eq!(status.manifest.video.unwrap().interruptions, Some(vec![lost(None)]));
}

#[tokio::test]
async fn a_stop_right_after_a_loss_that_cannot_continue_is_interrupted_too() {
    let fixture = Fixture::new(false);
    let (controller, _) = fixture.record().await;

    let termination = fixture.lose_runner(&controller).await;
    assert!(!controller.resume(termination).await);

    assert_eq!(controller.stop(false).await.phase, DaemonCapturePhase::Interrupted);
}

#[tokio::test]
async fn a_microphone_event_joins_the_timeline_until_the_video_stops() {
    let fixture = Fixture::new(true);
    let (controller, _) = fixture.record().await;
    let path = controller.timeline().path().to_owned();
    let event = MicrophoneEvent {
        source: "file".to_owned(),
        kind: "finished".to_owned(),
        timestamp: 42.0,
        duration: Some(1.0),
        text: None,
        file_name: Some("test.wav".to_owned()),
    };
    let microphone_entries = || -> Vec<serde_json::Value> {
        std::fs::read_to_string(&path)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
            .filter(|entry| entry["kind"] == "microphone")
            .collect()
    };

    controller.append_microphone(&event);
    let entries = microphone_entries();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["microphone"], serde_json::to_value(&event).unwrap());
    assert!(entries[0]["t"].is_u64());

    controller.stop(false).await;
    controller.append_microphone(&event);
    assert_eq!(microphone_entries().len(), 1);
}
