//! Owns the Session lease for one video being recorded. The lease stays until the video stops (its
//! owner asks, the device stops or the daemon shuts down); stopping always closes the files.
//!
//! A Session that ends under the video is not the video's end: where the device's provider can, the
//! same video goes on in the next Session (`resume`), and only a device that does not come back in
//! time interrupts it.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use tokio_util::sync::CancellationToken;
use trail_base::{
    ContinuousRuntimeClock, DeviceId, EventStream, OnDrop, RuntimeClock, SharedClock, TrailErrorCode, TrailResult,
    monotonic_deadline,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    MicrophoneEvent, ScreenAudioTrack, ScreenVideo, ScreenVideoContinuation, ScreenVideoEvent, ScreenVideoEventKind,
    ScreenVideoRequest, ScreenVideoSegment, ScreenVideoSound, ScreenVideoTermination, ScreenVideoTimeline,
    SessionOwnerRequest,
};
use trail_tools::ScreenReaderUtterance;

use crate::daemon_capture_format::DaemonCaptureFormat;
use crate::daemon_capture_manifest::{
    DaemonCaptureInterruption, DaemonCaptureManifest, DaemonCapturePhase, DaemonCaptureStatus, DaemonCaptureVideo,
    DaemonTimedCaptureView,
};
use crate::daemon_capture_store::{DaemonCaptureStore, failed};
use crate::daemon_still_stretches::DaemonStillStretches;
use crate::daemon_video_captions::DaemonVideoCaptions;
use crate::daemon_video_speech_recorder::{DaemonVideoSpeechRecorder, ReadScreenReaderSpeech};
use crate::screen_open::{ScreenOpenFailure, open_screen_with_usb_recovery};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

/// One Session's lease, as a video uses it.
#[async_trait]
pub trait VideoCaptureSession: Send + Sync {
    async fn start_screen_video(&self, request: ScreenVideoRequest) -> TrailResult<ScreenVideo>;
    async fn close(&self);
}

#[async_trait]
pub trait VideoCaptureSessions: Send + Sync {
    async fn open_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Arc<dyn VideoCaptureSession>>;
}

/// The video on one Session, and the lease that keeps it.
#[derive(Clone)]
struct Recording {
    session: Arc<dyn VideoCaptureSession>,
    video: ScreenVideo,
}

type Resuming = Shared<BoxFuture<'static, Option<Recording>>>;
type Stopping = Shared<BoxFuture<'static, DaemonCaptureStatus>>;

struct State {
    recording: Recording,
    /// The video without a Session: held open while `resuming` looks for the next one.
    held: Option<Arc<dyn ScreenVideoContinuation>>,
    /// Why it has none, until the video goes on or ends.
    loss: Option<TrailErrorCode>,
    resuming: Option<(Resuming, CancellationToken)>,
    resume_deadline: Option<u64>,
    stop_requested: bool,
    stopping: Option<Stopping>,
    manifest: DaemonCaptureManifest,
    /// What the screen reader says while the video records; finished before the timeline closes.
    speech: Option<DaemonVideoSpeechRecorder>,
    stopped: Option<DaemonCaptureManifest>,
}

struct Inner {
    capture_id: String,
    device_id: DeviceId,
    directory: PathBuf,
    store: DaemonCaptureStore,
    sessions: Arc<dyn VideoCaptureSessions>,
    owner: SessionOwnerRequest,
    sound: bool,
    clock: SharedClock,
    /// The video's timeline: a recording that goes on after a lost Session writes on this one.
    timeline: Arc<ScreenVideoTimeline>,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct DaemonVideoCaptureController {
    inner: Arc<Inner>,
}

impl DaemonVideoCaptureController {
    /// How long a device has to give its screen back before the video is interrupted, and the
    /// pause between tries.
    pub const RESUME_WINDOW: Duration = Duration::from_secs(30);
    pub const RESUME_PAUSE: Duration = Duration::from_secs(1);
    /// A part this long proves the screen is back: the next loss gets a whole window again.
    /// Shorter ones share it, so a screen that ends as soon as it opens does not keep the video
    /// trying forever.
    pub const PROVEN_PART: Duration = Duration::from_secs(5);

    /// `manifest` is the video's, still without media; the package already exists.
    pub async fn open(
        sessions: Arc<dyn VideoCaptureSessions>,
        store: DaemonCaptureStore,
        owner: SessionOwnerRequest,
        device_id: DeviceId,
        base: DaemonCaptureManifest,
        sound: bool,
        clock: SharedClock,
    ) -> TrailResult<Self> {
        let directory = store.folder(&base.id);
        // The recorder owns `video/`: its timeline and one folder of segments per panel, named
        // from there (the manifest names them from the package).
        let video_folder = video_folder(&directory);
        let recording = open_screen_with_usb_recovery(&device_id, clock.as_ref(), || async {
            // Only a new recording owns an empty directory. Never clear a continuation's files.
            std::fs::create_dir(&video_folder)
                .map_err(|error| ScreenOpenFailure::VideoStart(failed(&video_folder, &error)))?;
            let unfinished = OnDrop::new(|| {
                if let Err(error) = std::fs::remove_dir_all(&video_folder) {
                    LOG.debug("Unfinished video directory left", &[("error", LogValue::error(&error))]);
                }
            });
            let recording = open_recording(sessions.as_ref(), &device_id, &owner, &video_folder, sound, None).await?;
            unfinished.disarm();
            Ok(recording)
        })
        .await?;
        let mut manifest = base;
        manifest.video = Some(DaemonCaptureVideo::new(format!(
            "{}/{}",
            DaemonCaptureFormat::VIDEO_FOLDER,
            ScreenVideoRequest::TIMELINE_FILENAME
        )));
        let timeline = recording.video.timeline.clone();
        let controller = Self {
            inner: Arc::new(Inner {
                capture_id: manifest.id.clone(),
                device_id,
                directory,
                store,
                sessions,
                owner,
                sound,
                clock,
                timeline,
                state: Mutex::new(State {
                    recording,
                    held: None,
                    loss: None,
                    resuming: None,
                    resume_deadline: None,
                    stop_requested: false,
                    stopping: None,
                    manifest: manifest.clone(),
                    speech: None,
                    stopped: None,
                }),
            }),
        };
        if let Err(error) = controller.inner.store.write(&manifest) {
            controller.stop(false).await;
            return Err(error);
        }
        LOG.debug(
            "Video started",
            &[("capture", LogValue::id(&manifest.id)), ("device", LogValue::id(&controller.inner.device_id))],
        );
        Ok(controller)
    }

    pub fn capture_id(&self) -> &str {
        &self.inner.capture_id
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.inner.device_id
    }

    pub fn directory(&self) -> &Path {
        &self.inner.directory
    }

    pub fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.inner.timeline.clone()
    }

    /// Keeps what the device's screen reader says on the video's timeline until the video stops:
    /// `batches` is the speech follower's stream for this device, `read` reads its journal by mark.
    pub fn record_speech(&self, batches: EventStream<Vec<ScreenReaderUtterance>>, read: ReadScreenReaderSpeech) {
        let mut state = self.inner.state();
        if state.stopped.is_some() || state.stop_requested || state.speech.is_some() {
            return;
        }
        let timeline = state.recording.video.timeline.clone();
        // The wall-clock time of the video's first instant: speech carries wall-clock times.
        let elapsed = timeline.offset(ContinuousRuntimeClock.now());
        let zero = SystemTime::now() - Duration::from_nanos(elapsed);
        let recorder = DaemonVideoSpeechRecorder::new(zero, read, Arc::new(move |event| timeline.append(&event)));
        recorder.start(batches);
        state.speech = Some(recorder);
    }

    /// Puts a microphone event on the timeline, at the video's clock now.
    pub fn append_microphone(&self, event: &MicrophoneEvent) {
        let timeline = self.timeline();
        let mut entry =
            ScreenVideoEvent::new(timeline.offset(ContinuousRuntimeClock.now()), ScreenVideoEventKind::Microphone);
        entry.microphone = Some(event.clone());
        timeline.append(&entry);
    }

    /// Puts a client's 3D views on the timeline, each at its time on the video's clock (now less
    /// its age). Nothing once stopped; returns how many were written.
    pub fn append(&self, views: &[DaemonTimedCaptureView]) -> usize {
        let state = self.inner.state();
        if state.stopped.is_some() {
            return 0;
        }
        let timeline = &state.recording.video.timeline;
        let now = timeline.offset(ContinuousRuntimeClock.now());
        for timed in views {
            let mut event =
                ScreenVideoEvent::new(now.saturating_sub(timed.age_nanoseconds), ScreenVideoEventKind::View);
            event.hinge_angle_degrees = Some(timed.view.hinge_angle_degrees);
            event.rotation = Some(timed.view.rotation.clone());
            event.fold_turn_share = Some(timed.view.fold_turn_share);
            timeline.append(&event);
        }
        views.len()
    }

    /// Waits until the Session or the screen stream ends under the video; `None` once the video is
    /// stopped.
    pub async fn termination(&self) -> Option<ScreenVideoTermination> {
        let video = {
            let state = self.inner.state();
            if state.stopped.is_some() || state.stop_requested {
                return None;
            }
            state.recording.video.clone()
        };
        video.termination().await
    }

    /// Goes on with the video in the device's next Session, from a new segment of the same
    /// package. False when this device's recordings cannot continue or it did not give its screen
    /// back in time: the video is then over, and its owner calls `stop(true)`.
    pub async fn resume(&self, termination: ScreenVideoTermination) -> bool {
        let (resuming, continuation) = {
            let mut state = self.inner.state();
            if state.stopped.is_some() || state.stop_requested {
                return false;
            }
            state.loss = Some(termination.error.code);
            let Some(continuation) = termination.continuation.clone() else { return false };
            let now = self.inner.clock.now();
            let end = continuation.end_nanoseconds();
            let lived = end - end.min(state.recording.video.start_nanoseconds);
            let deadline = match state.resume_deadline {
                Some(deadline) if lived < monotonic_deadline(Self::PROVEN_PART, 0) => deadline,
                _ => monotonic_deadline(Self::RESUME_WINDOW, now),
            };
            state.resume_deadline = Some(deadline);
            LOG.debug(
                "Video lost its Session; going on in the next one",
                &[
                    ("capture", LogValue::id(&self.inner.capture_id)),
                    ("error.code", LogValue::public(termination.error.code.as_str())),
                    ("recorded.ms", LogValue::public(end / 1_000_000)),
                ],
            );
            let lost = state.recording.session.clone();
            let inner = self.inner.clone();
            let cancelled = CancellationToken::new();
            let token = cancelled.clone();
            let next = continuation.clone();
            let task = tokio::spawn(async move {
                lost.close().await;
                inner.open_next(next, deadline, token).await
            });
            // The task fails only when the runtime is shutting down.
            let resuming = task.map(|joined| joined.ok().flatten()).boxed().shared();
            state.held = Some(continuation.clone());
            state.resuming = Some((resuming.clone(), cancelled));
            (resuming, continuation)
        };
        let next = resuming.await;
        let mut state = self.inner.state();
        // A stop that came meanwhile waits for the same task and closes whatever it left.
        if state.stop_requested {
            return false;
        }
        state.resuming = None;
        let Some(next) = next else { return false };
        self.inner.go_on(&mut state, next, continuation.as_ref());
        true
    }

    pub fn status(&self) -> DaemonCaptureStatus {
        self.inner.status()
    }

    /// Stops recording, closes the files, writes the final manifest and releases the Session.
    /// When `interrupted` is true (stream lost or taken mid-recording), `ended_at` stays `None` so
    /// the Capture rests as `Interrupted` while keeping any finalized segments readable. So it does
    /// when the video is stopped while its device is away. Idempotent: the first call decides, and
    /// the ones that come while it closes the files wait for it.
    pub async fn stop(&self, interrupted: bool) -> DaemonCaptureStatus {
        let stopping = {
            let mut state = self.inner.state();
            state.stop_requested = true;
            state
                .stopping
                .get_or_insert_with(|| {
                    let inner = self.inner.clone();
                    let fallback = self.inner.clone();
                    let task = tokio::spawn(async move { inner.finish(interrupted).await });
                    task.map(move |joined| joined.unwrap_or_else(|_| fallback.status())).boxed().shared()
                })
                .clone()
        };
        stopping.await
    }

    /// Keeps what was learned after the video began (app details, preview) in the manifest it
    /// will write.
    pub fn update(&self, change: impl FnOnce(&mut DaemonCaptureManifest)) {
        let mut state = self.inner.state();
        let state = &mut *state;
        change(state.stopped.as_mut().unwrap_or(&mut state.manifest));
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn status(&self) -> DaemonCaptureStatus {
        let state = self.state();
        match &state.stopped {
            Some(stopped) => DaemonCaptureStatus::resting(stopped.clone(), &self.directory),
            None => DaemonCaptureStatus::new(state.manifest.clone(), DaemonCapturePhase::Recording, &self.directory),
        }
    }

    /// The video has a Session again: what it lost stays written, never hidden.
    fn go_on(&self, state: &mut State, next: Recording, continuation: &dyn ScreenVideoContinuation) {
        let lost = continuation.end_nanoseconds();
        let gap = next.video.start_nanoseconds.max(lost) - lost;
        interrupt(state, lost, Some(gap));
        state.held = None;
        state.recording = next;
        // Written now: a daemon that dies before the stop must not leave the stretch untold.
        if let Err(error) = self.store.write(&state.manifest) {
            LOG.debug(
                "Video manifest could not be written after an interruption",
                &[("capture", LogValue::id(&self.capture_id)), ("error.type", LogValue::error(&error))],
            );
        }
        LOG.debug(
            "Video goes on",
            &[("capture", LogValue::id(&self.capture_id)), ("gap.ms", LogValue::public(gap / 1_000_000))],
        );
    }

    async fn open_next(
        &self,
        continuation: Arc<dyn ScreenVideoContinuation>,
        deadline: u64,
        cancelled: CancellationToken,
    ) -> Option<Recording> {
        while !cancelled.is_cancelled() {
            let folder = video_folder(&self.directory);
            match open_recording(
                self.sessions.as_ref(),
                &self.device_id,
                &self.owner,
                &folder,
                self.sound,
                Some(continuation.clone()),
            )
            .await
            {
                Ok(recording) => return Some(recording),
                Err(failure) => LOG.debug(
                    "The video's device did not give its screen back yet",
                    &[("capture", LogValue::id(&self.capture_id)), ("error", LogValue::error(failure.error()))],
                ),
            }
            let next = monotonic_deadline(DaemonVideoCaptureController::RESUME_PAUSE, self.clock.now());
            if next >= deadline {
                return None;
            }
            tokio::select! {
                () = cancelled.cancelled() => {
                    LOG.debug(
                        "Video stopped before its device came back",
                        &[("capture", LogValue::id(&self.capture_id))],
                    );
                    return None;
                }
                () = self.clock.sleep_until(next) => {}
            }
        }
        None
    }

    async fn finish(&self, ended: bool) -> DaemonCaptureStatus {
        let resuming = self.state().resuming.as_ref().map(|(task, cancelled)| (task.clone(), cancelled.clone()));
        if let Some((task, cancelled)) = resuming {
            cancelled.cancel();
            let next = task.await;
            let mut state = self.state();
            if state.resuming.take().is_some()
                && let (Some(next), Some(held)) = (next, state.held.clone())
            {
                self.go_on(&mut state, next, held.as_ref());
            }
        }
        let (speech, away) = {
            let mut state = self.state();
            if state.stopped.is_some() {
                drop(state);
                return self.status();
            }
            (state.speech.take(), state.held.is_some() || state.loss.is_some())
        };
        let spoke = match speech {
            Some(speech) => speech.finish(away).await > 0,
            None => false,
        };
        let (held, recording) = {
            let state = self.state();
            (state.held.clone(), state.recording.clone())
        };
        let interrupted = ended || away;
        let media = match held {
            Some(held) => held.finish().await,
            None => recording.video.stop().await,
        };
        // One hold of the lock from the manifest read to the final one, so no `update` is lost.
        let last = {
            let mut state = self.state();
            if interrupted {
                interrupt(&mut state, media.duration_nanoseconds, None);
            }
            let mut last = state.manifest.clone();
            if let Some(video) = &mut last.video {
                if !interrupted {
                    video.ended_at = Some(SystemTime::now());
                }
                video.duration_nanoseconds = Some(media.duration_nanoseconds);
                video.still_stretches = DaemonStillStretches::excluding_interruptions(media.still_stretches, video);
                // The recorder names files inside `video/`; the manifest names them from the package.
                video.sound = match media.sound {
                    ScreenVideoSound::Recorded(track) => ScreenVideoSound::Recorded(ScreenAudioTrack {
                        file: format!("{}/{}", DaemonCaptureFormat::VIDEO_FOLDER, track.file),
                        ..track
                    }),
                    other => other,
                };
                video.segments = media
                    .segments
                    .iter()
                    .map(|segment| ScreenVideoSegment {
                        file: format!("{}/{}", DaemonCaptureFormat::VIDEO_FOLDER, segment.file),
                        ..segment.clone()
                    })
                    .collect();
                // What the reader said, as captions, read once from the timeline now that it is closed.
                if spoke {
                    let captions = DaemonVideoCaptions::read(video, &self.directory);
                    video.captions = (!captions.is_empty()).then_some(captions);
                }
            }
            state.stopped = Some(last.clone());
            last
        };
        if let Err(error) = self.store.write(&last) {
            LOG.debug(
                "Video manifest could not be written at stop",
                &[("capture", LogValue::id(&self.capture_id)), ("error.type", LogValue::error(&error))],
            );
        }
        recording.session.close().await;
        LOG.debug(
            if interrupted { "Video interrupted" } else { "Video stopped" },
            &[
                ("capture", LogValue::id(&self.capture_id)),
                ("segments", LogValue::public(media.segments.len())),
                ("elapsed.ms", LogValue::public(media.duration_nanoseconds / 1_000_000)),
            ],
        );
        self.status()
    }
}

fn interrupt(state: &mut State, start: u64, duration: Option<u64>) {
    let code = state.loss.take().unwrap_or(TrailErrorCode::HostTransportUnavailable);
    if let Some(video) = &mut state.manifest.video {
        video.interruptions.get_or_insert_default().push(DaemonCaptureInterruption {
            start_nanoseconds: start,
            duration_nanoseconds: duration,
            code: code.as_str().to_owned(),
        });
    }
}

fn video_folder(directory: &Path) -> PathBuf {
    directory.join(DaemonCaptureFormat::VIDEO_FOLDER)
}

async fn open_recording(
    sessions: &dyn VideoCaptureSessions,
    device_id: &DeviceId,
    owner: &SessionOwnerRequest,
    directory: &Path,
    sound: bool,
    continuing: Option<Arc<dyn ScreenVideoContinuation>>,
) -> Result<Recording, ScreenOpenFailure> {
    let session = sessions.open_session(device_id, owner).await.map_err(ScreenOpenFailure::VideoSession)?;
    let mut request = ScreenVideoRequest::new(directory, sound);
    request.continuing = continuing;
    match session.start_screen_video(request).await {
        Ok(video) => Ok(Recording { session, video }),
        Err(error) => {
            session.close().await;
            Err(ScreenOpenFailure::VideoStart(error))
        }
    }
}
