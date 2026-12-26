//! A video of an iOS Simulator: every panel that draws gets its own `IosSimulatorVideoTrack`, in
//! the panel's native buffer layout. A buffer that changes shape (a classic simulator turned, the
//! Duo's inner panel laid out upright while unfolded) closes the panel's segment and opens the
//! next, so a file never changes size. Geometry changes go to the timeline as they reach the hub.
//!
//! Fed on the hub's media queue; `stop` may run anywhere.

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use trail_base::ContinuousRuntimeClock;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    PlatformScreenVideoRecording, ScreenGeometry, ScreenPixelSize, ScreenVideoEvent, ScreenVideoEventKind,
    ScreenVideoMedia, ScreenVideoSegment, ScreenVideoSound, ScreenVideoSoundUnavailableReason, ScreenVideoStillness,
    ScreenVideoTimeline,
};

use super::sound::RecorderAudio;
use super::track::{IosSimulatorVideoTrack, IosSimulatorVideoTrackStatistics};
use crate::stream::{CallbackQueue, IosSimulatorFramebuffer};

const HINGE_STEP_DEGREES: f64 = 0.5;

struct Panel {
    name: String,
    track: Arc<IosSimulatorVideoTrack>,
    segment: u32,
    start_nanoseconds: u64,
}

struct Closed {
    panel: String,
    start_nanoseconds: u64,
    track: Arc<IosSimulatorVideoTrack>,
    statistics: IosSimulatorVideoTrackStatistics,
}

#[derive(Default)]
struct State {
    panels: HashMap<String, Panel>,
    last_geometry: Option<ScreenGeometry>,
    last_turns: Option<i64>,
    last_hinge: Option<f64>,
    stopped: bool,
    closing: Vec<JoinHandle<Closed>>,
}

/// The sound asked for: `None` inside when nothing on this host can write it.
type Audio = Option<Option<RecorderAudio>>;

struct Inner {
    directory: PathBuf,
    timeline: Arc<ScreenVideoTimeline>,
    media_queue: CallbackQueue,
    runtime: tokio::runtime::Handle,
    audio: Audio,
    /// Told of every picture that changes and every block of sound, to find the still stretches.
    stillness: Arc<ScreenVideoStillness>,
    detach: Box<dyn Fn() + Send + Sync>,
    state: Mutex<State>,
}

pub struct IosSimulatorVideoRecorder {
    inner: Arc<Inner>,
    /// The first `stop` starts the work; every caller waits for its media.
    stopping: Mutex<Option<watch::Receiver<Option<ScreenVideoMedia>>>>,
}

impl IosSimulatorVideoRecorder {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        directory: PathBuf,
        timeline: Arc<ScreenVideoTimeline>,
        media_queue: CallbackQueue,
        runtime: tokio::runtime::Handle,
        audio: Option<Option<RecorderAudio>>,
        stillness: Arc<ScreenVideoStillness>,
        detach: Box<dyn Fn() + Send + Sync>,
    ) -> Arc<Self> {
        Arc::new(Self {
            inner: Arc::new(Inner {
                directory,
                timeline,
                media_queue,
                runtime,
                audio,
                stillness,
                detach,
                state: Mutex::default(),
            }),
            stopping: Mutex::new(None),
        })
    }

    /// Starts the tap on the simulator `udid`. Called once, after the screen source is running.
    /// Failures end in the sink's `abandon`, never in the video.
    pub fn start_audio(&self, udid: &str) {
        if let Some(Some(audio)) = &self.inner.audio {
            audio.tap.start(udid, audio.sink.clone());
        }
    }

    /// A frame from any panel: the lit one or the one going dark. Runs on the media queue.
    pub fn record(&self, frame: &IosSimulatorFramebuffer) {
        if frame.width == 0 || frame.height == 0 {
            return;
        }
        let (track, opened) = self.inner.track_for(frame);
        if let Some(opened) = opened {
            self.inner.timeline.append(&opened);
        }
        if let Some(track) = track {
            track.append(frame);
        }
    }

    /// The geometry the hub published with a lit-panel frame and the turn that brings that frame
    /// upright; only a change reaches the timeline.
    pub fn record_geometry(&self, geometry: ScreenGeometry, upright_quarter_turns: i64, monotonic: u64) {
        {
            let mut state = self.inner.lock();
            if state.stopped
                || (state.last_geometry == Some(geometry) && state.last_turns == Some(upright_quarter_turns))
            {
                return;
            }
            state.last_geometry = Some(geometry);
            state.last_turns = Some(upright_quarter_turns);
        }
        let mut event = ScreenVideoEvent::new(self.inner.timeline.offset(monotonic), ScreenVideoEventKind::Geometry);
        event.geometry = Some(geometry);
        event.upright_quarter_turns = Some(upright_quarter_turns);
        self.inner.timeline.append(&event);
    }

    /// A hinge reading; one that moved less than `HINGE_STEP_DEGREES` since the last recorded is
    /// dropped (the guest reports at 60 Hz through a sweep and jitters a little at rest).
    pub fn record_hinge(&self, degrees: f64, monotonic: u64) {
        {
            let mut state = self.inner.lock();
            if state.stopped || state.last_hinge.is_some_and(|last| (degrees - last).abs() < HINGE_STEP_DEGREES) {
                return;
            }
            state.last_hinge = Some(degrees);
        }
        let mut event = ScreenVideoEvent::new(self.inner.timeline.offset(monotonic), ScreenVideoEventKind::Fold);
        event.hinge_angle_degrees = Some(degrees);
        self.inner.timeline.append(&event);
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The track the frame belongs to, opening a segment when the panel is new or changed shape.
    fn track_for(
        &self,
        frame: &IosSimulatorFramebuffer,
    ) -> (Option<Arc<IosSimulatorVideoTrack>>, Option<ScreenVideoEvent>) {
        let at = self.timeline.offset(frame.captured_at_monotonic_nanoseconds);
        let mut state = self.lock();
        if state.stopped {
            return (None, None);
        }
        let key = frame.descriptor.identifier.clone();
        if let Some(panel) = state.panels.get(&key)
            && panel.track.width == frame.width
            && panel.track.height == frame.height
        {
            return (Some(panel.track.clone()), None);
        }
        let count = state.panels.len();
        let previous = state.panels.remove(&key);
        let name = previous.as_ref().map_or_else(|| format!("panel-{count}"), |panel| panel.name.clone());
        let segment = previous.as_ref().map_or(0, |panel| panel.segment) + 1;
        if let Some(previous) = previous {
            let closing = self.close(previous, frame.captured_at_monotonic_nanoseconds);
            state.closing.push(closing);
        }
        // One folder per panel, its segments in order: `panel-0/0001.mp4`.
        let file = format!("{name}/{segment:04}.mp4");
        let opened = fs::create_dir_all(self.directory.join(&name)).map_err(|error| error.to_string()).and_then(|()| {
            let track = IosSimulatorVideoTrack::new(
                self.directory.join(&file),
                frame.width,
                frame.height,
                self.timeline.started_at_monotonic_nanoseconds(),
                self.media_queue.clone(),
                self.stillness.clone(),
            )
            .map_err(|error| error.to_string())?;
            let size =
                ScreenPixelSize::new(frame.width as i64, frame.height as i64).map_err(|error| error.to_string())?;
            Ok((track, size))
        });
        match opened {
            Ok((track, size)) => {
                state
                    .panels
                    .insert(key, Panel { name: name.clone(), track: track.clone(), segment, start_nanoseconds: at });
                LOG.debug(
                    "Video segment opened",
                    &[
                        ("file", LogValue::private(file.clone())),
                        ("width", LogValue::public(frame.width)),
                        ("height", LogValue::public(frame.height)),
                    ],
                );
                let mut event = ScreenVideoEvent::new(at, ScreenVideoEventKind::Segment);
                event.panel = Some(name);
                event.file = Some(file);
                event.pixel_size = Some(size);
                (Some(track), Some(event))
            }
            Err(cause) => {
                LOG.debug(
                    "Video segment could not open",
                    &[("file", LogValue::private(file)), ("cause", LogValue::private(cause))],
                );
                (None, None)
            }
        }
    }

    fn close(&self, panel: Panel, monotonic: u64) -> JoinHandle<Closed> {
        self.runtime.spawn_blocking(move || {
            let statistics = panel.track.finish(monotonic);
            Closed { panel: panel.name, start_nanoseconds: panel.start_nanoseconds, track: panel.track, statistics }
        })
    }

    async fn finish(self: Arc<Self>) -> ScreenVideoMedia {
        (self.detach)();
        // The tap stops first, so its last blocks are in the sink before the file closes.
        if let Some(Some(audio)) = &self.audio {
            audio.tap.stop().await;
        }
        let stop = ContinuousRuntimeClock::shared().now();
        let inner = self.clone();
        let closing = self
            .runtime
            .spawn_blocking(move || {
                let mut closing = Vec::new();
                inner.media_queue.exec_sync(|| {
                    let mut state = inner.lock();
                    state.stopped = true;
                    let open: Vec<_> = state.panels.drain().map(|(_, panel)| inner.close(panel, stop)).collect();
                    closing = std::mem::take(&mut state.closing);
                    closing.extend(open);
                });
                closing
            })
            .await
            .unwrap_or_else(|error| {
                LOG.debug("Video panels could not be closed", &[("cause", LogValue::error(&error))]);
                Vec::new()
            });
        let mut segments = Vec::new();
        for task in closing {
            let closed = match task.await {
                Ok(closed) => closed,
                Err(error) => {
                    LOG.debug("Video track could not be closed", &[("cause", LogValue::error(&error))]);
                    continue;
                }
            };
            if closed.statistics.written_frames == 0 {
                continue;
            }
            let Ok(size) = ScreenPixelSize::new(closed.track.width as i64, closed.track.height as i64) else {
                continue;
            };
            // Named from the recording's folder, as the timeline names it.
            let file = closed
                .track
                .path()
                .strip_prefix(&self.directory)
                .unwrap_or_else(|_| closed.track.path())
                .to_string_lossy()
                .into_owned();
            segments.push(ScreenVideoSegment {
                panel: closed.panel,
                file,
                pixel_size: size,
                codec: "hevc".to_owned(),
                start_nanoseconds: closed.start_nanoseconds,
                frames: closed.statistics.written_frames,
                skipped_frames: closed.statistics.skipped_frames,
                byte_count: closed.statistics.written_bytes,
            });
        }
        segments.sort_by(|a, b| (a.start_nanoseconds, &a.file).cmp(&(b.start_nanoseconds, &b.file)));
        let duration = self.timeline.offset(stop);
        let sound = match &self.audio {
            Some(Some(audio)) => audio.sink.finish(duration).await,
            Some(None) => ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed),
            None => ScreenVideoSound::Off,
        };
        let still_stretches = Some(self.stillness.stretches(duration, &sound));
        LOG.debug(
            "Video stopped",
            &[("segments", LogValue::public(segments.len())), ("duration_ms", LogValue::public(duration / 1_000_000))],
        );
        ScreenVideoMedia { segments, duration_nanoseconds: duration, sound, still_stretches }
    }
}

#[async_trait]
impl PlatformScreenVideoRecording for IosSimulatorVideoRecorder {
    fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.inner.timeline.clone()
    }

    async fn stop(&self) -> ScreenVideoMedia {
        let mut media = {
            let mut stopping = self.stopping.lock().unwrap_or_else(PoisonError::into_inner);
            stopping
                .get_or_insert_with(|| {
                    let (sender, receiver) = watch::channel(None);
                    let inner = self.inner.clone();
                    self.inner.runtime.spawn(async move {
                        sender.send_replace(Some(inner.finish().await));
                    });
                    receiver
                })
                .clone()
        };
        let finished = media.wait_for(Option::is_some).await.ok().and_then(|media| media.clone());
        finished.unwrap_or_else(|| {
            // The task that closes the files died; say what is known.
            LOG.debug("Video stop did not report its media", &[]);
            ScreenVideoMedia {
                segments: Vec::new(),
                duration_nanoseconds: 0,
                sound: ScreenVideoSound::Off,
                still_stretches: None,
            }
        })
    }
}
