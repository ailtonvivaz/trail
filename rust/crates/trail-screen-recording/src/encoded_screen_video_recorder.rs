//! Records a live encoded screen stream into MP4 segments and `timeline.jsonl`.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::{OnceCell, watch};
use tokio::task::JoinHandle;
use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline, run_to_completion};
use trail_logging::LogValue;
use trail_runtime::{
    PlatformScreenVideoRecording, ScreenGeometry, ScreenStreamEpoch, ScreenVideoContinuation, ScreenVideoEvent,
    ScreenVideoEventKind, ScreenVideoMedia, ScreenVideoRequest, ScreenVideoSegment, ScreenVideoSound,
    ScreenVideoStillness, ScreenVideoTimeline, ScreenVideoUnexpectedTermination,
};
use trail_stream::{EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamEvent};

use crate::encoded_screen_video_track::{EncodedScreenVideoTrack, LOG};
use crate::screen_video_sound_track::ScreenVideoSoundTrack;

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every change completes before its lock is let go.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Debug, Clone, Default)]
struct Recorded {
    segments: Vec<ScreenVideoSegment>,
    /// Segments opened so far, the empty ones too: the next file takes the next number.
    segments_opened: u32,
    end_nanoseconds: u64,
}

/// A video between two recorders. One object for the whole video: a recorder that continues it puts
/// its own segments here when it ends.
pub struct EncodedScreenVideoContinuation {
    timeline: Arc<ScreenVideoTimeline>,
    sound: Option<Arc<dyn ScreenVideoSoundTrack>>,
    /// Told of every picture that changes, across the recorders that go on with the video.
    stillness: Arc<ScreenVideoStillness>,
    recorded: Mutex<Recorded>,
    finished: OnceCell<ScreenVideoMedia>,
}

#[async_trait]
impl ScreenVideoContinuation for EncodedScreenVideoContinuation {
    fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.timeline.clone()
    }

    fn end_nanoseconds(&self) -> u64 {
        locked(&self.recorded).end_nanoseconds
    }

    /// Closes the sound at the last picture's end, so both stop together, and the timeline.
    async fn finish(&self) -> ScreenVideoMedia {
        self.finished
            .get_or_init(|| async {
                let recorded = locked(&self.recorded).clone();
                let sound = match &self.sound {
                    Some(sound) => sound.finish(recorded.end_nanoseconds).await,
                    None => ScreenVideoSound::Off,
                };
                self.timeline.close();
                ScreenVideoMedia {
                    still_stretches: Some(self.stillness.stretches(recorded.end_nanoseconds, &sound)),
                    segments: recorded.segments,
                    duration_nanoseconds: recorded.end_nanoseconds,
                    sound,
                }
            })
            .await
            .clone()
    }
}

struct ActiveTrack {
    track: EncodedScreenVideoTrack,
    epoch: ScreenStreamEpoch,
    file: String,
    start_nanoseconds: u64,
}

/// The pictures of one recorder.
struct Writer {
    directory: PathBuf,
    timeline: Arc<ScreenVideoTimeline>,
    stillness: Arc<ScreenVideoStillness>,
    active: Option<ActiveTrack>,
    recorded: Recorded,
    closed: Vec<ScreenVideoSegment>,
    pending_configuration: Option<EncodedScreenChunk>,
    last_geometry: Option<ScreenGeometry>,
    finished: bool,
}

impl Writer {
    /// Processes one chunk. Returns an error only when a writer or configuration failure ends
    /// the recording.
    async fn handle(&mut self, chunk: EncodedScreenChunk) -> Option<TrailError> {
        if self.finished {
            return None;
        }
        match chunk.kind {
            ScreenStreamChunkKind::Configuration => {
                self.pending_configuration = Some(chunk);
                None
            }
            ScreenStreamChunkKind::Keyframe => {
                if let Some(configuration) = self.pending_configuration.take_if(|c| c.epoch == chunk.epoch) {
                    let same_format = self.active.as_ref().is_some_and(|active| {
                        let track = &active.track;
                        track.codec() == configuration.codec
                            && *track.configuration() == configuration.payload
                            && chunk.geometry.pixel_size.is_none_or(|size| size == track.visible_size())
                    });
                    if !same_format {
                        self.close_active(chunk.captured_at_monotonic_nanoseconds).await;
                        if let Err(error) = self.open_segment(&configuration, &chunk) {
                            return Some(error);
                        }
                        self.record_geometry(chunk.geometry, chunk.captured_at_monotonic_nanoseconds);
                        return None;
                    }
                    if let Some(active) = self.active.as_mut() {
                        active.epoch = chunk.epoch;
                    }
                }
                let active = self.active.as_mut().filter(|active| active.epoch == chunk.epoch)?;
                let error = active.track.append(chunk.payload, true, chunk.captured_at_monotonic_nanoseconds);
                if error.is_none() {
                    self.record_geometry(chunk.geometry, chunk.captured_at_monotonic_nanoseconds);
                }
                error
            }
            ScreenStreamChunkKind::Delta => {
                // A pending configuration of a new epoch waits for its keyframe.
                if self.pending_configuration.as_ref().is_some_and(|c| c.epoch == chunk.epoch) {
                    return None;
                }
                let active = self.active.as_mut().filter(|active| active.epoch == chunk.epoch)?;
                active.track.append(chunk.payload, false, chunk.captured_at_monotonic_nanoseconds)
            }
        }
    }

    /// Both Android producers emit upright pictures in the video's own geometry, so nothing is
    /// turned.
    fn record_geometry(&mut self, geometry: ScreenGeometry, monotonic_nanoseconds: u64) {
        if self.last_geometry == Some(geometry) {
            return;
        }
        self.last_geometry = Some(geometry);
        let mut event =
            ScreenVideoEvent::new(self.timeline.offset(monotonic_nanoseconds), ScreenVideoEventKind::Geometry);
        event.geometry = Some(geometry);
        event.upright_quarter_turns = Some(0);
        self.timeline.append(&event);
    }

    fn open_segment(&mut self, configuration: &EncodedScreenChunk, keyframe: &EncodedScreenChunk) -> TrailResult<()> {
        self.recorded.segments_opened += 1;
        let panel = EncodedScreenVideoRecorder::PANEL_NAME;
        std::fs::create_dir_all(self.directory.join(panel)).map_err(|error| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not open the next video segment.")
                .detail("cause", error.to_string())
        })?;
        let file = format!("{panel}/{:04}.mp4", self.recorded.segments_opened);
        let track = EncodedScreenVideoTrack::new(
            self.directory.join(&file),
            configuration.codec,
            configuration.payload.clone(),
            keyframe.geometry.pixel_size.or(configuration.geometry.pixel_size),
            self.timeline.started_at_monotonic_nanoseconds(),
            Some(self.stillness.clone()),
        )?;
        let at = self.timeline.offset(keyframe.captured_at_monotonic_nanoseconds);
        let mut event = ScreenVideoEvent::new(at, ScreenVideoEventKind::Segment);
        event.panel = Some(panel.to_owned());
        event.file = Some(file.clone());
        event.pixel_size = Some(track.visible_size());
        self.timeline.append(&event);
        let active = self.active.insert(ActiveTrack { track, epoch: keyframe.epoch, file, start_nanoseconds: at });
        match active.track.append(keyframe.payload.clone(), true, keyframe.captured_at_monotonic_nanoseconds) {
            Some(error) => Err(error),
            None => Ok(()),
        }
    }

    async fn close_active(&mut self, stop_nanoseconds: u64) {
        let Some(ActiveTrack { track, file, start_nanoseconds, .. }) = self.active.take() else { return };
        let pixel_size = track.visible_size();
        let codec = track.codec();
        // Finishing copies the whole segment: off the async threads.
        match tokio::task::spawn_blocking(move || track.finish(stop_nanoseconds)).await {
            Ok(statistics) if statistics.written_frames > 0 => self.closed.push(ScreenVideoSegment {
                panel: EncodedScreenVideoRecorder::PANEL_NAME.to_owned(),
                file,
                pixel_size,
                codec: codec.as_str().to_owned(),
                start_nanoseconds,
                frames: statistics.written_frames,
                skipped_frames: statistics.skipped_frames,
                byte_count: statistics.written_bytes,
            }),
            Ok(_) => {}
            Err(error) => LOG.error("Video segment could not be finished", &[("cause", LogValue::error(&error))]),
        }
    }

    /// Closes the pictures and returns the whole video's, with what came before this recorder. The
    /// first call decides the end.
    async fn finish(&mut self, stop_nanoseconds: u64) -> Recorded {
        if !self.finished {
            self.finished = true;
            self.close_active(stop_nanoseconds).await;
            self.recorded.end_nanoseconds = self.timeline.offset(stop_nanoseconds);
            self.closed.sort_by(|a, b| (a.start_nanoseconds, &a.file).cmp(&(b.start_nanoseconds, &b.file)));
            self.recorded.segments.append(&mut self.closed);
        }
        self.recorded.clone()
    }
}

/// How the recording is being closed; the first way chosen stays.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Closing {
    Open,
    Stopping,
    Suspending,
}

struct Recorder {
    video: Arc<EncodedScreenVideoContinuation>,
    continuable: bool,
    subscription: Arc<dyn PlatformScreenStreamSubscription>,
    writer: tokio::sync::Mutex<Writer>,
    clock: SharedClock,
    stop_requested: AtomicBool,
    closing: Mutex<Closing>,
    /// Why the recording ended, once it has; `Some(None)` for a requested end.
    ended: watch::Sender<Option<Option<TrailError>>>,
    pump: tokio::sync::Mutex<Option<JoinHandle<()>>>,
}

impl Recorder {
    fn stop_requested(&self) -> bool {
        self.stop_requested.load(Ordering::SeqCst)
    }

    fn resolve(&self, error: Option<TrailError>) {
        self.ended.send_if_modified(|ended| {
            let first = ended.is_none();
            if first {
                *ended = Some(error);
            }
            first
        });
    }

    /// Ends the subscription and closes the pictures. The sound file and the timeline stay open.
    /// Idempotent.
    async fn close_pictures(&self, waiting_for_pump: bool) {
        self.subscription.cancel();
        if waiting_for_pump {
            let mut pump = self.pump.lock().await;
            if let Some(task) = pump.as_mut() {
                if let Err(error) = task.await {
                    LOG.error("Video recording pump failed", &[("cause", LogValue::error(&error))]);
                }
                *pump = None;
            }
        }
        let mut writer = self.writer.lock().await;
        let recorded = writer.finish(self.clock.now()).await;
        *locked(&self.video.recorded) = recorded;
    }

    /// `false` when the recording was already being closed.
    fn choose(&self, way: Closing) -> bool {
        let mut closing = locked(&self.closing);
        if *closing != Closing::Open {
            return false;
        }
        *closing = way;
        self.stop_requested.store(true, Ordering::SeqCst);
        true
    }

    async fn run_pump(&self) {
        let mut failure = None;
        let mut writer_failed = false;
        loop {
            match self.subscription.next().await {
                Ok(Some(event)) => {
                    if self.stop_requested() {
                        break;
                    }
                    let ScreenStreamEvent::Chunk(chunk) = event else { continue };
                    if let Some(error) = self.writer.lock().await.handle(chunk).await {
                        failure = Some(error);
                        writer_failed = true;
                        break;
                    }
                }
                Ok(None) => break,
                Err(terminal) => {
                    if !self.stop_requested() {
                        failure = Some(terminal.error);
                    }
                    break;
                }
            }
        }
        if failure.is_none() && !self.stop_requested() {
            failure = Some(
                TrailError::new(TrailErrorCode::HostTransportUnavailable, "The screen stream ended while recording.")
                    .retryable(true),
            );
        }
        let Some(failure) = failure else { return };
        LOG.debug("Encoded screen video ended unexpectedly", &[("cause", LogValue::error(&failure))]);
        // A stream that ended can start again on the same video; a file that cannot be written
        // cannot.
        if self.continuable && !writer_failed {
            if self.choose(Closing::Suspending) {
                if let Some(sound) = &self.video.sound {
                    sound.suspend();
                }
                self.close_pictures(false).await;
            }
        } else {
            self.close_pictures(false).await;
            self.video.finish().await;
        }
        self.resolve(Some(failure));
    }
}

/// What a recorder starts with.
pub struct EncodedScreenVideoStart {
    /// The folder, and the video this one goes on from. The sound flag is answered by `sound`.
    pub request: ScreenVideoRequest,
    pub subscription: Arc<dyn PlatformScreenStreamSubscription>,
    pub clock: SharedClock,
    /// The sound file of a video asked to have sound; `None` records none. A recording that
    /// continues another keeps that one's.
    pub sound: Option<Arc<dyn ScreenVideoSoundTrack>>,
    /// Whether the recording is held open when its Session or stream ends.
    pub continuable: bool,
    pub startup_timeout: Duration,
}

/// Records a live encoded screen stream straight into MP4 segments and `timeline.jsonl`. `start`
/// waits for the first configuration and keyframe, so the video's zero is its first real picture
/// and a failed start leaves no video behind.
///
/// A stream that ends by itself finishes every open segment, and `unexpected_termination` says why.
///
/// With `continuable`, a recording whose Session is retired or whose stream ends is held open
/// instead of closed (`suspend`): a recorder started on the next Session with that continuation goes
/// on in the same folder, on the same timeline, from a new segment.
pub struct EncodedScreenVideoRecorder {
    inner: Arc<Recorder>,
    start_nanoseconds: u64,
}

impl EncodedScreenVideoRecorder {
    pub const DEFAULT_STARTUP_TIMEOUT: Duration = Duration::from_secs(15);
    pub const PANEL_NAME: &'static str = "panel-0";

    pub async fn start(start: EncodedScreenVideoStart) -> TrailResult<Arc<Self>> {
        let EncodedScreenVideoStart { request, subscription, clock, sound, continuable, startup_timeout } = start;
        // A start that fails, or whose caller leaves, lets go of the stream.
        let cancel = {
            let subscription = subscription.clone();
            OnDrop::new(move || subscription.cancel())
        };
        let (configuration, keyframe) = initial_sync_point(subscription.as_ref(), &clock, startup_timeout).await?;

        let continues = request.continuing.is_some();
        let video = match request.continuing {
            Some(continuing) => {
                let continuing: Arc<dyn std::any::Any + Send + Sync> = continuing;
                continuing.downcast::<EncodedScreenVideoContinuation>().map_err(|_| {
                    TrailError::new(TrailErrorCode::Internal, "This recorder cannot continue that video.")
                })?
            }
            None => {
                let timeline = ScreenVideoTimeline::new(
                    request.directory.join(ScreenVideoRequest::TIMELINE_FILENAME),
                    keyframe.captured_at_monotonic_nanoseconds,
                )?;
                Arc::new(EncodedScreenVideoContinuation {
                    timeline: Arc::new(timeline),
                    sound,
                    stillness: Arc::new(ScreenVideoStillness::new()),
                    recorded: Mutex::default(),
                    finished: OnceCell::new(),
                })
            }
        };
        let mut writer = Writer {
            directory: request.directory,
            timeline: video.timeline.clone(),
            stillness: video.stillness.clone(),
            active: None,
            recorded: locked(&video.recorded).clone(),
            closed: Vec::new(),
            pending_configuration: None,
            last_geometry: None,
            finished: false,
        };
        writer.open_segment(&configuration, &keyframe)?;
        writer.record_geometry(keyframe.geometry, keyframe.captured_at_monotonic_nanoseconds);
        cancel.disarm();

        if continues && let Some(sound) = &video.sound {
            sound.resume();
        }
        let start_nanoseconds = video.timeline.offset(keyframe.captured_at_monotonic_nanoseconds);
        let inner = Arc::new(Recorder {
            video,
            continuable,
            subscription,
            writer: tokio::sync::Mutex::new(writer),
            clock,
            stop_requested: AtomicBool::new(false),
            closing: Mutex::new(Closing::Open),
            ended: watch::Sender::new(None),
            pump: tokio::sync::Mutex::new(None),
        });
        let pumping = inner.clone();
        *inner.pump.lock().await = Some(tokio::spawn(async move { pumping.run_pump().await }));
        Ok(Arc::new(Self { inner, start_nanoseconds }))
    }
}

/// Reads until a configuration and a keyframe of its epoch arrived.
async fn initial_sync_point(
    subscription: &dyn PlatformScreenStreamSubscription,
    clock: &SharedClock,
    timeout: Duration,
) -> TrailResult<(EncodedScreenChunk, EncodedScreenChunk)> {
    let deadline = monotonic_deadline(timeout, clock.now());
    let read = async {
        let mut latest: Option<EncodedScreenChunk> = None;
        while let Some(event) = subscription.next().await.map_err(|terminal| terminal.error)? {
            let ScreenStreamEvent::Chunk(chunk) = event else { continue };
            match chunk.kind {
                ScreenStreamChunkKind::Configuration => latest = Some(chunk),
                ScreenStreamChunkKind::Keyframe => {
                    if let Some(configuration) = latest.take_if(|c| c.epoch == chunk.epoch) {
                        return Ok::<_, TrailError>((configuration, chunk));
                    }
                }
                ScreenStreamChunkKind::Delta => {}
            }
        }
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The screen stream ended before the first video frame arrived.",
        )
        .retryable(true))
    };
    tokio::select! {
        biased;
        result = read => result,
        () = clock.sleep_until(deadline) => Err(TrailError::new(
            TrailErrorCode::Timeout,
            "Timed out waiting for the first video frame from the device.",
        )
        .retryable(true)
        .detail("operation", "screen-video-start")),
    }
}

#[async_trait]
impl PlatformScreenVideoRecording for EncodedScreenVideoRecorder {
    fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.inner.video.timeline.clone()
    }

    fn unexpected_termination(&self) -> Option<ScreenVideoUnexpectedTermination> {
        let mut ended = self.inner.ended.subscribe();
        Some(Box::pin(async move {
            match ended.wait_for(Option::is_some).await {
                Ok(ended) => ended.clone().flatten(),
                // The recorder was dropped without ever ending: nothing is left to report.
                Err(_) => None,
            }
        }))
    }

    fn start_nanoseconds(&self) -> u64 {
        self.start_nanoseconds
    }

    fn suspend(self: Arc<Self>) -> JoinHandle<Option<Arc<dyn ScreenVideoContinuation>>> {
        let inner = self.inner.clone();
        if !inner.continuable {
            inner.stop_requested.store(true, Ordering::SeqCst);
            return tokio::spawn(async move {
                self.stop().await;
                None
            });
        }
        let began = inner.choose(Closing::Suspending);
        // What the sound source says while it is let go is about the Session, not the video.
        if began && let Some(sound) = &inner.video.sound {
            sound.suspend();
        }
        let stopping = *locked(&inner.closing) == Closing::Stopping;
        tokio::spawn(async move {
            if stopping {
                inner.close_pictures(true).await;
                inner.video.finish().await;
                return None;
            }
            inner.close_pictures(true).await;
            if began {
                inner.resolve(None);
            }
            Some(inner.video.clone() as Arc<dyn ScreenVideoContinuation>)
        })
    }

    async fn stop(&self) -> ScreenVideoMedia {
        let inner = self.inner.clone();
        let began = inner.choose(Closing::Stopping);
        if !began {
            // A recording held open that nobody goes on with is closed for good.
            *locked(&inner.closing) = Closing::Stopping;
        }
        run_to_completion(async move {
            inner.close_pictures(true).await;
            let media = inner.video.finish().await;
            if began {
                inner.resolve(None);
            }
            media
        })
        .await
    }
}
