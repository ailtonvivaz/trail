//! The Android mirror over the Emulator's own gRPC screen stream, encoded on the host.
//!
//! The Emulator composes the screen on the host, so it shows what no capture inside the guest can:
//! `FLAG_SECURE` windows (PIN, pattern, fingerprint enrollment, banking apps) and the boot animation
//! while the guest reboots. Nothing of Trail runs in the guest for video.
//!
//! Frames arrive push-on-change through a shared file (MMAP transport), are turned upright for the
//! interface's rotation, converted to BGRA and encoded (low-latency H.264). The interface rotation
//! comes from the guest's `configuration_changed` log signal (the Emulator frame follows only the
//! physical rotation).
//!
//! One task owns the frames, the rotation changes and the keyframe and visual requests, so packets
//! leave in order (configuration before its keyframe, nothing of an old epoch after a new one). A
//! newer frame replaces the one waiting while it encodes.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use tokio::sync::{mpsc, oneshot};
use trail_android::log::STREAM;
use trail_android::single_display;
use trail_android_control::{
    AndroidEmulatorFrameBuffer, AndroidEmulatorFrameFile, AndroidEmulatorScreenCapturing, AndroidEmulatorScreenFrame,
    AndroidEmulatorScreenPixelFormat, AndroidEmulatorScreenRotation,
};
use trail_base::{Buffering, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, FrameEvidence, ProbeVerdict, ScreenGeometry, ScreenStreamEpoch, ScreenStreamStallReason,
    ScreenStreamStallTiming, SessionTeardownReport,
};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamFormat, ScreenStreamProducerMetricsRecorder};

use super::android_display_rotation_signal::{
    AndroidDisplayRotationChanges, AndroidDisplayRotationSignaling, AndroidEmulatorFrameRotation,
};
use super::android_emulator_frame_converter::AndroidEmulatorFrameConverter;
use super::h264_encoder::{
    H264CompressionOutcome, H264Encoder, H264EncoderConfiguration, H264EncoderFactory, H264Picture,
};
use crate::shared::{
    AndroidGeometryResolver, AndroidScreenStreamEventHandler, AndroidScreenStreamPacket,
    AndroidScreenStreamSourceEvent, AndroidScreenStreamSourcing, AndroidScreenStreamTerminalHandler,
    AndroidScreenStreamVisualFrame, AndroidStreamGeometry, AndroidStreamSourceCallbacks, ScreenStreamWatchdog,
    stall_reason_name,
};

/// How long a teardown waits for the Emulator to close the frames file, and how often it looks.
const RELEASE_TIME: Duration = Duration::from_secs(2);
const RELEASE_INTERVAL: Duration = Duration::from_millis(50);

#[derive(Debug, Clone)]
pub struct AndroidEmulatorScreenStreamConfiguration {
    /// The frame's long side; the Emulator scales into a square bound so either orientation fits
    /// (720×1600 on a 1080×2400 panel).
    pub maximum_size: i64,
    pub encoder: H264EncoderConfiguration,
    /// The guest reports a fold's new panel some time after its frames change; about 1.5 s covers
    /// it. Only a foldable reads live geometry, and only the last frame is kept, so the wait holds
    /// the mirror's picture without piling video up. Slept on the source's clock.
    pub live_geometry_retry_delays: Vec<Duration>,
}

impl Default for AndroidEmulatorScreenStreamConfiguration {
    fn default() -> Self {
        Self {
            maximum_size: 1_600,
            encoder: H264EncoderConfiguration {
                target_frame_rate: 60,
                average_bit_rate: 8_000_000,
                ..Default::default()
            },
            live_geometry_retry_delays: [0, 100, 200, 300, 400, 500].map(Duration::from_millis).to_vec(),
        }
    }
}

/// The Session's Emulator connection (or a fake): the stream rides it.
pub type AndroidEmulatorScreenConnectionProvider =
    Arc<dyn Fn() -> TrailResult<Arc<dyn AndroidEmulatorScreenCapturing>> + Send + Sync>;
/// The interface's `Surface.ROTATION_*` (0...3), read from the guest.
pub type AndroidInterfaceRotationReader = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<i64>> + Send + Sync>;

/// What the source needs to run.
#[derive(Clone)]
pub struct AndroidEmulatorScreenStreamDependencies {
    pub serial: String,
    pub connection: AndroidEmulatorScreenConnectionProvider,
    /// The file the Emulator writes frames into.
    pub mapping_path: PathBuf,
    pub rotation_signal: Arc<dyn AndroidDisplayRotationSignaling>,
    pub read_rotation: AndroidInterfaceRotationReader,
    /// The device's current geometry (a foldable changes panel, size and density under a running
    /// stream); `None` keeps the geometry the stream opened with.
    pub live_geometry: Option<AndroidGeometryResolver>,
    pub encoder_factory: Arc<dyn H264EncoderFactory>,
    pub configuration: AndroidEmulatorScreenStreamConfiguration,
    pub clock: SharedClock,
}

enum Command {
    Keyframe,
    VisualSample,
    Rotation(i64),
    /// Compares a screenshot with the last frame received.
    Probe(AndroidEmulatorScreenFrame, oneshot::Sender<Option<ProbeVerdict>>),
    Stalled(ScreenStreamStallReason),
}

type Teardown = Shared<BoxFuture<'static, SessionTeardownReport>>;

enum Phase {
    Idle,
    Running { commands: mpsc::UnboundedSender<Command>, cancel: oneshot::Sender<()>, task: Teardown },
    Stopped(Teardown),
}

pub struct AndroidEmulatorScreenStreamSource {
    dependencies: AndroidEmulatorScreenStreamDependencies,
    phase: Mutex<Phase>,
}

impl AndroidEmulatorScreenStreamSource {
    pub fn new(dependencies: AndroidEmulatorScreenStreamDependencies) -> Self {
        Self { dependencies, phase: Mutex::new(Phase::Idle) }
    }

    fn lock(&self) -> MutexGuard<'_, Phase> {
        self.phase.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn send(&self, command: Command) {
        if let Phase::Running { commands, .. } = &*self.lock() {
            // The task ends only through `stop`, which leaves `Running` first.
            let _ = commands.send(command);
        }
    }

    /// The mapping file is the only resource this source leaves on disk.
    async fn mapping_absence_report(&self) -> SessionTeardownReport {
        absence_report(removed(|| AndroidEmulatorFrameFile::remove_file(&self.dependencies.mapping_path)).await)
    }
}

#[async_trait]
impl AndroidScreenStreamSourcing for AndroidEmulatorScreenStreamSource {
    fn start(
        &self,
        declared_geometry: ScreenGeometry,
        on_event: AndroidScreenStreamEventHandler,
        on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()> {
        self.dependencies.encoder_factory.check_available()?;
        let mut phase = self.lock();
        if !matches!(*phase, Phase::Idle) {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "The Android Emulator stream source may only be started once.",
            ));
        }
        let (commands, receiver) = mpsc::unbounded_channel();
        let (cancel, cancelled) = oneshot::channel();
        let callbacks = Arc::new(AndroidStreamSourceCallbacks::new(on_event, on_terminal));
        let pipeline = Pipeline::new(self.dependencies.clone(), declared_geometry, callbacks.clone(), commands.clone());
        let task = tokio::spawn(run(pipeline, receiver, cancelled, callbacks));
        let task = task
            .map(|result| match result {
                Ok(report) => report,
                Err(error) => {
                    STREAM.debug("android_emulator_stream_task_failed", &[("cause", LogValue::private(error))]);
                    SessionTeardownReport::new(false, Vec::new())
                }
            })
            .boxed()
            .shared();
        *phase = Phase::Running { commands, cancel, task };
        Ok(())
    }

    fn request_keyframe(&self) {
        self.send(Command::Keyframe);
    }

    fn request_visual_sample(&self) {
        self.send(Command::VisualSample);
    }

    async fn stop(&self) -> SessionTeardownReport {
        let task = {
            let mut phase = self.lock();
            match std::mem::replace(&mut *phase, Phase::Idle) {
                Phase::Running { cancel, task, .. } => {
                    // The task may already be gone; awaiting it says so.
                    let _ = cancel.send(());
                    *phase = Phase::Stopped(task.clone());
                    Some(task)
                }
                Phase::Stopped(task) => {
                    *phase = Phase::Stopped(task.clone());
                    Some(task)
                }
                Phase::Idle => {
                    *phase =
                        Phase::Stopped(futures_util::future::ready(SessionTeardownReport::clean()).boxed().shared());
                    None
                }
            }
        };
        match task {
            Some(task) => task.await,
            None => self.mapping_absence_report().await,
        }
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> SessionTeardownReport {
        self.stop().await;
        self.mapping_absence_report().await
    }
}

/// Whether `remove` deleted the frames file. Windows does not delete one that is open, and the Emulator
/// closes it a moment after its stream ends: there it is tried until [`RELEASE_TIME`] is over.
async fn removed(remove: impl Fn() -> bool) -> bool {
    let started = tokio::time::Instant::now();
    loop {
        if remove() {
            return true;
        }
        if !cfg!(windows) || started.elapsed() >= RELEASE_TIME {
            return false;
        }
        tokio::time::sleep(RELEASE_INTERVAL).await;
    }
}

fn absence_report(removed: bool) -> SessionTeardownReport {
    if removed {
        return SessionTeardownReport::clean();
    }
    SessionTeardownReport::new(
        false,
        vec![CleanupFailure::new(
            "android-emulator-frame-mapping",
            TrailErrorCode::HostTransportUnavailable,
            "The Android Emulator frame mapping file could not be removed.",
        )],
    )
}

async fn run(
    mut pipeline: Pipeline,
    mut commands: mpsc::UnboundedReceiver<Command>,
    mut cancelled: oneshot::Receiver<()>,
    callbacks: Arc<AndroidStreamSourceCallbacks>,
) -> SessionTeardownReport {
    let failure = tokio::select! {
        biased;
        _ = &mut cancelled => None,
        result = pipeline.drive(&mut commands) => Some(result),
    };
    if let Some(result) = failure {
        let error = match result {
            Ok(()) => {
                TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android Emulator screen stream ended.")
                    .retryable(true)
                    .detail("serial", pipeline.dependencies.serial.clone())
            }
            Err(error) => error,
        };
        STREAM.debug(
            "android_emulator_stream_failed",
            &[("serial", LogValue::private(&pipeline.dependencies.serial)), ("cause", LogValue::private(&error))],
        );
        callbacks.finish(error);
        // The resources stay until the owner stops the source. A dropped sender is a stop too.
        let _ = cancelled.await;
    }
    callbacks.stop();
    pipeline.shutdown().await
}

/// What the current epoch encodes: the frame's shape and rotations, and the geometry the stream
/// declares for it. Any change is a new epoch with its own encoder.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Layout {
    frame_width: u32,
    frame_height: u32,
    physical_rotation: AndroidEmulatorScreenRotation,
    surface_rotation: i64,
    turns: i64,
    geometry: ScreenGeometry,
}

struct Encoder {
    epoch: ScreenStreamEpoch,
    session: Box<dyn H264Encoder>,
    frame_index: u64,
}

struct Pipeline {
    dependencies: AndroidEmulatorScreenStreamDependencies,
    declared_geometry: ScreenGeometry,
    callbacks: Arc<AndroidStreamSourceCallbacks>,
    commands: mpsc::UnboundedSender<Command>,
    metrics: ScreenStreamProducerMetricsRecorder,
    mapping: Option<AndroidEmulatorFrameFile>,
    /// Reused for reads of the mapping.
    mapped: Vec<u8>,
    surface_rotation: Option<i64>,
    layout: Option<Layout>,
    encoder: Option<Encoder>,
    epoch_count: u64,
    /// The newest frame (pixels empty when they live in the mapping), re-rendered when the rotation
    /// changes after the screen went still.
    last_frame: Option<AndroidEmulatorScreenFrame>,
    /// The upright picture of the newest frame, encoded again for a key frame.
    last_picture: Option<Box<dyn H264Picture>>,
    keyframe_pending: bool,
    visual_pending: bool,
    /// Producer statistics follow the iOS cadence: the first keyframe, then at most every 30
    /// encoded frames and 500 ms, so `trail stream` and the UI read the same numbers.
    statistics_encoded_frame_count: u64,
    last_statistics: Option<(u64, u64)>,
}

impl Pipeline {
    fn new(
        dependencies: AndroidEmulatorScreenStreamDependencies,
        declared_geometry: ScreenGeometry,
        callbacks: Arc<AndroidStreamSourceCallbacks>,
        commands: mpsc::UnboundedSender<Command>,
    ) -> Self {
        Self {
            dependencies,
            declared_geometry,
            callbacks,
            commands,
            metrics: ScreenStreamProducerMetricsRecorder::new(),
            mapping: None,
            mapped: Vec::new(),
            surface_rotation: None,
            layout: None,
            encoder: None,
            epoch_count: 0,
            last_frame: None,
            last_picture: None,
            keyframe_pending: true,
            visual_pending: false,
            statistics_encoded_frame_count: 0,
            last_statistics: None,
        }
    }

    fn serial(&self) -> LogValue {
        LogValue::private(&self.dependencies.serial)
    }

    /// Returns when the frame stream ends; an error ends it too.
    async fn drive(&mut self, commands: &mut mpsc::UnboundedReceiver<Command>) -> TrailResult<()> {
        let size = self.dependencies.configuration.maximum_size;
        let path = self.dependencies.mapping_path.clone();
        if let Some(directory) = path.parent() {
            prepare_directory(directory).map_err(|error| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android Emulator frame mapping could not be created.",
                )
                .retryable(true)
                .detail("operation", "mkdir")
                .detail("errno", error.raw_os_error().unwrap_or_default().to_string())
                .detail("cause", error.to_string())
                .detail("path", directory.display().to_string())
            })?;
        }
        let mapping = AndroidEmulatorFrameFile::create(&path, (size * size * 4) as usize)?;
        let handle = mapping.handle();
        self.mapping = Some(mapping);
        self.metrics.set_active_source(true);
        self.surface_rotation = Some((self.dependencies.read_rotation)().await?);
        let mut frames = (self.dependencies.connection)()?.screen_frames(
            AndroidEmulatorScreenPixelFormat::Rgb888,
            size,
            size,
            0,
            Some(&handle),
            Buffering::Newest(1),
        );
        // Both stop with this call: a late tick or log line has nobody to tell.
        let watchdog = self.watchdog();
        watchdog.start();
        let _rotation_watch = OwnedTask::spawn(watch_rotation(self.dependencies.clone(), self.commands.clone()));
        loop {
            tokio::select! {
                frame = frames.next() => {
                    let Some(frame) = frame? else { return Ok(()) };
                    // An inactive display's empty frame is still the Emulator talking.
                    watchdog.note_frame(FrameEvidence::Liveness);
                    if !is_empty_frame(&frame) {
                        self.ingest(frame).await?;
                    }
                }
                Some(command) = commands.recv() => self.handle(command).await?,
            }
        }
    }

    async fn handle(&mut self, command: Command) -> TrailResult<()> {
        match command {
            Command::Keyframe => {
                if let Err(error) = self.request_keyframe().await {
                    STREAM.debug(
                        "android_emulator_keyframe_failed",
                        &[("serial", self.serial()), ("cause", LogValue::private(error))],
                    );
                }
            }
            Command::VisualSample => match (&self.last_picture, &self.layout) {
                (Some(_), Some(layout)) => self.emit_visual(layout.geometry),
                _ => self.visual_pending = true,
            },
            Command::Rotation(rotation) => self.rotate(rotation).await,
            Command::Probe(shot, reply) => {
                // A watchdog that stopped waiting needs no verdict.
                let _ = reply.send(self.compare(&shot));
            }
            Command::Stalled(reason) => {
                STREAM.debug(
                    "android_emulator_stream_restart",
                    &[("serial", self.serial()), ("reason", LogValue::public(stall_reason_name(reason)))],
                );
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android Emulator screen stream stalled.",
                )
                .retryable(true)
                .detail("serial", self.dependencies.serial.clone())
                .detail("cause", stall_reason_name(reason)));
            }
        }
        Ok(())
    }

    fn watchdog(&self) -> ScreenStreamWatchdog {
        let probe_commands = self.commands.downgrade();
        let restart_commands = self.commands.downgrade();
        let dependencies = self.dependencies.clone();
        ScreenStreamWatchdog::new(
            ScreenStreamStallTiming::ANDROID_EMULATOR,
            self.dependencies.clock.clone(),
            Arc::new(move || {
                let commands = probe_commands.clone();
                let dependencies = dependencies.clone();
                async move { probe_screen(&dependencies, commands.upgrade()?).await }.boxed()
            }),
            Arc::new(move |reason| {
                if let Some(commands) = restart_commands.upgrade() {
                    // A closed channel means the pipeline is already gone.
                    let _ = commands.send(Command::Stalled(reason));
                }
            }),
        )
    }

    /// Whether the screenshot shows the same picture as the last frame received; `None` when that
    /// cannot be told.
    fn compare(&mut self, shot: &AndroidEmulatorScreenFrame) -> Option<ProbeVerdict> {
        // An inactive display has nothing to show: nothing to be stale against.
        if is_empty_frame(shot) {
            return Some(ProbeVerdict::Unchanged);
        }
        let Some(last) = &self.last_frame else { return Some(ProbeVerdict::Differs) };
        let Some(bytes_per_pixel) = shot.format.bytes_per_pixel() else { return Some(ProbeVerdict::Differs) };
        if shot.width != last.width || shot.height != last.height || shot.rotation != last.rotation {
            return Some(ProbeVerdict::Differs);
        }
        let byte_count = shot.width as usize * shot.height as usize * bytes_per_pixel;
        if shot.pixels.len() < byte_count {
            return None;
        }
        let last_pixels: &[u8] = if last.pixels.is_empty() {
            let mapping = self.mapping.as_ref()?;
            if byte_count > mapping.byte_count() {
                return None;
            }
            if let Err(error) = mapping.read(byte_count, &mut self.mapped) {
                STREAM.debug(
                    "android_emulator_stall_probe_failed",
                    &[("serial", self.serial()), ("cause", LogValue::private(error))],
                );
                return None;
            }
            &self.mapped
        } else {
            if last.pixels.len() < byte_count {
                return Some(ProbeVerdict::Differs);
            }
            &last.pixels[..byte_count]
        };
        Some(if shot.pixels[..byte_count] == *last_pixels { ProbeVerdict::Unchanged } else { ProbeVerdict::Differs })
    }

    async fn rotate(&mut self, rotation: i64) {
        if self.surface_rotation == Some(rotation) {
            return;
        }
        STREAM.debug(
            "android_emulator_rotation_changed",
            &[
                ("serial", self.serial()),
                ("from", LogValue::public(self.surface_rotation)),
                ("to", LogValue::public(rotation)),
            ],
        );
        self.surface_rotation = Some(rotation);
        // A turn whose last frame already arrived would otherwise stay on its side until the screen
        // changes again.
        let Some(frame) = self.last_frame.clone() else { return };
        if let Err(error) = self.ingest(frame).await {
            STREAM.debug(
                "android_emulator_rotation_rerender_failed",
                &[("serial", self.serial()), ("cause", LogValue::private(error))],
            );
        }
    }

    /// An idle screen sends no frames (push-on-change), so a new decoder gets the last frame
    /// re-encoded as an IDR instead of waiting for the next change.
    async fn request_keyframe(&mut self) -> TrailResult<()> {
        self.keyframe_pending = true;
        if self.encoder.is_none() {
            return Ok(());
        }
        let captured_at = self.dependencies.clock.now();
        self.encode(captured_at).await
    }

    async fn ingest(&mut self, mut frame: AndroidEmulatorScreenFrame) -> TrailResult<()> {
        let Some(surface_rotation) = self.surface_rotation else { return Ok(()) };
        let captured_at = self.dependencies.clock.now();
        let turns = AndroidEmulatorFrameRotation::upright_turns(frame.rotation, surface_rotation);
        // An epoch whose encoder could not start is begun again, or it would never send a frame.
        let same_epoch = self.encoder.is_some()
            && self.layout.is_some_and(|layout| {
                layout.frame_width == frame.width
                    && layout.frame_height == frame.height
                    && layout.physical_rotation == frame.rotation
                    && layout.surface_rotation == surface_rotation
            });
        if !same_epoch {
            self.begin_epoch(&frame, surface_rotation, turns).await?;
            if self.is_unwritten(&frame)?
                && let Some(shot) = self.screenshot_of(&frame).await
            {
                frame = shot;
            }
        }
        // The previous picture is released only now, so the encoder cannot hand its memory out
        // while it is still the newest one.
        self.last_picture = self.convert(&frame, turns)?;
        self.last_frame = Some(frame);
        if let Some(encoder) = &self.encoder {
            self.metrics.record_captured_frame(encoder.epoch);
        }
        self.encode(captured_at).await?;
        if self.visual_pending
            && let Some(layout) = self.layout
        {
            self.visual_pending = false;
            self.emit_visual(layout.geometry);
        }
        Ok(())
    }

    /// Whether the frames file has none of the picture this notice announces: on Windows the Emulator
    /// puts its own file at the path and announces the first frame without writing it there. A black
    /// screen reads the same.
    fn is_unwritten(&mut self, frame: &AndroidEmulatorScreenFrame) -> TrailResult<bool> {
        let (Some(mapping), Some(bytes_per_pixel)) = (&self.mapping, frame.format.bytes_per_pixel()) else {
            return Ok(false);
        };
        let byte_count = frame.width as usize * frame.height as usize * bytes_per_pixel;
        // A frame in the message has its picture; one that does not fit is refused by `convert`.
        if !frame.pixels.is_empty() || byte_count > mapping.byte_count() {
            return Ok(false);
        }
        mapping.read(byte_count, &mut self.mapped)?;
        Ok(is_blank(&self.mapped))
    }

    /// The picture `frame` announces, asked for by itself: a still screen sends no second notice, so
    /// the mirror would stay black until the watchdog looks. `None` keeps the frame as it came.
    async fn screenshot_of(&self, frame: &AndroidEmulatorScreenFrame) -> Option<AndroidEmulatorScreenFrame> {
        let shot = match take_screenshot(&self.dependencies).await {
            Ok(shot) => shot,
            Err(error) => {
                STREAM.debug(
                    "android_emulator_first_picture_failed",
                    &[("serial", self.serial()), ("cause", LogValue::private(error))],
                );
                return None;
            }
        };
        let same_shape = pictures_same_shape(&shot, frame);
        STREAM.debug(
            "android_emulator_first_picture",
            &[("serial", self.serial()), ("sameShape", LogValue::public(same_shape))],
        );
        // Another shape is a screen that turned or folded since: its own notice follows.
        same_shape.then_some(shot)
    }

    /// `None` without an encoder to lend the picture.
    fn convert(&mut self, frame: &AndroidEmulatorScreenFrame, turns: i64) -> TrailResult<Option<Box<dyn H264Picture>>> {
        let Some(bytes_per_pixel) = frame.format.bytes_per_pixel() else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Emulator streamed a frame format Trail cannot encode.",
            ));
        };
        let (width, height) = (i64::from(frame.width), i64::from(frame.height));
        let byte_count = frame.width as usize * frame.height as usize * bytes_per_pixel;
        let pixels: &[u8] = if frame.pixels.is_empty() {
            let mapping = self.mapping.as_ref().filter(|mapping| byte_count <= mapping.byte_count());
            let Some(mapping) = mapping else {
                return Err(TrailError::new(
                    TrailErrorCode::ProtocolMismatch,
                    "The Android Emulator frame does not fit its shared mapping.",
                )
                .detail("frame", format!("{width}x{height}")));
            };
            mapping.read(byte_count, &mut self.mapped)?;
            &self.mapped
        } else {
            if frame.pixels.len() < byte_count {
                return Err(TrailError::new(
                    TrailErrorCode::ProtocolMismatch,
                    "The Android Emulator frame is truncated.",
                ));
            }
            &frame.pixels
        };
        let Some(encoder) = &self.encoder else { return Ok(None) };
        let mut picture = encoder.session.make_picture()?;
        AndroidEmulatorFrameConverter::upright(picture.as_mut(), pixels, frame.format, width, height, turns)?;
        Ok(Some(picture))
    }

    /// A new shape or rotation: the geometry is resolved again and the encoder restarts, so the
    /// first packet of the epoch is its configuration and an IDR.
    async fn begin_epoch(
        &mut self,
        frame: &AndroidEmulatorScreenFrame,
        surface_rotation: i64,
        turns: i64,
    ) -> TrailResult<()> {
        let (width, height) =
            AndroidEmulatorFrameConverter::upright_size(i64::from(frame.width), i64::from(frame.height), turns);
        let geometry_start = self.dependencies.clock.now();
        let declared = self.current_declared_geometry(width, height).await;
        let geometry = if self.dependencies.live_geometry.is_none() {
            // One panel: the display is the interface's turn this epoch is drawn at, not the one
            // declared before the guest turned.
            single_display::geometry(
                &AndroidStreamGeometry::encoded(width, height, &single_display::without_display(&declared)?)?,
                surface_rotation,
                single_display::native_pixel_size(&declared, surface_rotation),
            )?
        } else {
            AndroidStreamGeometry::encoded(
                width,
                height,
                &AndroidStreamGeometry::declared(&declared, surface_rotation)?,
            )?
        };
        let session_start = self.dependencies.clock.now();
        self.layout = Some(Layout {
            frame_width: frame.width,
            frame_height: frame.height,
            physical_rotation: frame.rotation,
            surface_rotation,
            turns,
            geometry,
        });
        if let Some(previous) = self.encoder.take() {
            previous.session.close();
        }
        self.epoch_count = self.epoch_count.wrapping_add(1);
        let epoch = ScreenStreamEpoch::new(self.epoch_count)?;
        self.metrics.begin_epoch(epoch);
        let session =
            self.dependencies.encoder_factory.make_encoder(width, height, &self.dependencies.configuration.encoder)?;
        self.encoder = Some(Encoder { epoch, session, frame_index: 0 });
        let session_end = self.dependencies.clock.now();
        let milliseconds = |from: u64, to: u64| to.saturating_sub(from) / 1_000_000;
        STREAM.debug(
            "android_emulator_stream_epoch",
            &[
                ("serial", self.serial()),
                ("frame", LogValue::private(format!("{}x{}", frame.width, frame.height))),
                ("physical", LogValue::private(format!("{:?}", frame.rotation))),
                ("surface", LogValue::public(surface_rotation)),
                ("turns", LogValue::public(turns)),
                ("video", LogValue::private(format!("{width}x{height}"))),
                ("geometryMs", LogValue::public(milliseconds(geometry_start, session_start))),
                ("encoderMs", LogValue::public(milliseconds(session_start, session_end))),
            ],
        );
        self.metrics.set_active_encoder(true);
        self.keyframe_pending = true;
        Ok(())
    }

    /// The geometry the stream declares: a foldable's live one (its panel can change), read again
    /// while it contradicts the video's shape (the guest mid-switch); otherwise the one the stream
    /// opened with, turned by the encoder when the interface turned.
    ///
    /// A reading that differs from the video only by a quarter turn is the panel the video shows,
    /// not yet turned (a fold followed at once by a turn the guest has not reported): it names the
    /// panel better than the geometry from before the fold, and `encoded` turns it.
    async fn current_declared_geometry(&mut self, width: i64, height: i64) -> ScreenGeometry {
        let Some(live_geometry) = self.dependencies.live_geometry.clone() else { return self.declared_geometry };
        let size_of = |geometry: &ScreenGeometry| {
            geometry.pixel_size.map_or_else(|| "none".to_owned(), |size| format!("{}x{}", size.width, size.height))
        };
        let video = || LogValue::private(format!("{width}x{height}"));
        let mut unturned_panel = None;
        for (attempt, delay) in self.dependencies.configuration.live_geometry_retry_delays.iter().enumerate() {
            if !delay.is_zero() {
                self.dependencies.clock.sleep_for(*delay).await;
            }
            match live_geometry().await {
                Ok(live) => {
                    if AndroidStreamGeometry::same_shape(&live, width, height) {
                        self.declared_geometry = live;
                        return live;
                    }
                    if AndroidStreamGeometry::same_shape(&live, height, width) {
                        unturned_panel = Some(live);
                    }
                    STREAM.debug(
                        "android_emulator_live_geometry_disagrees",
                        &[
                            ("serial", self.serial()),
                            ("attempt", LogValue::public(attempt)),
                            ("live", LogValue::private(size_of(&live))),
                            ("video", video()),
                        ],
                    );
                }
                Err(error) => STREAM.debug(
                    "android_emulator_live_geometry_unresolved",
                    &[
                        ("serial", self.serial()),
                        ("attempt", LogValue::public(attempt)),
                        ("cause", LogValue::private(error)),
                    ],
                ),
            }
        }
        if let Some(panel) = unturned_panel {
            STREAM.debug(
                "android_emulator_live_geometry_unturned_panel",
                &[("serial", self.serial()), ("live", LogValue::private(size_of(&panel))), ("video", video())],
            );
            self.declared_geometry = panel;
        }
        self.declared_geometry
    }

    async fn encode(&mut self, captured_at: u64) -> TrailResult<()> {
        let Some(layout) = self.layout else { return Ok(()) };
        let (Some(encoder), Some(picture)) = (self.encoder.as_mut(), self.last_picture.as_ref()) else {
            return Ok(());
        };
        let force = std::mem::take(&mut self.keyframe_pending);
        let frame_index = encoder.frame_index;
        encoder.frame_index += 1;
        let epoch = encoder.epoch;
        let encode_start = self.dependencies.clock.now();
        self.metrics.record_capture_to_encode_start(epoch, encode_start.saturating_sub(captured_at));
        self.metrics.set_encode_in_flight(true);
        let outcome = encoder.session.encode(picture.as_ref(), frame_index, force).await;
        self.metrics.set_encode_in_flight(false);
        self.metrics.record_encode(epoch.raw_value(), self.dependencies.clock.now().saturating_sub(encode_start));
        match outcome? {
            H264CompressionOutcome::Encoded(output) => {
                self.metrics.record_encoded_payload_materialization(epoch.raw_value(), output.payload.len());
                self.metrics.record_encoded_frame(epoch, output.payload.len(), output.is_keyframe);
                if let Some(configuration) = output.decoder_configuration {
                    self.emit_packet(ScreenStreamChunkKind::Configuration, captured_at, layout.geometry, configuration);
                }
                let kind =
                    if output.is_keyframe { ScreenStreamChunkKind::Keyframe } else { ScreenStreamChunkKind::Delta };
                self.emit_packet(kind, captured_at, layout.geometry, output.payload);
                self.publish_statistics_if_due(output.is_keyframe, epoch);
                if force && !output.is_keyframe {
                    self.keyframe_pending = true;
                }
            }
            H264CompressionOutcome::Dropped => {
                self.metrics.record_producer_dropped_frame(epoch);
                if force {
                    self.keyframe_pending = true;
                }
            }
        }
        Ok(())
    }

    fn emit_packet(&self, kind: ScreenStreamChunkKind, captured_at: u64, geometry: ScreenGeometry, payload: Bytes) {
        self.callbacks.emit(AndroidScreenStreamSourceEvent::Packet(AndroidScreenStreamPacket {
            kind,
            format: ScreenStreamFormat::Avcc,
            captured_at_monotonic_nanoseconds: captured_at,
            geometry,
            payload,
        }));
    }

    fn publish_statistics_if_due(&mut self, is_keyframe: bool, epoch: ScreenStreamEpoch) {
        self.statistics_encoded_frame_count = self.statistics_encoded_frame_count.wrapping_add(1);
        let now = self.dependencies.clock.now();
        let due = match self.last_statistics {
            Some((frames, at)) => {
                self.statistics_encoded_frame_count.saturating_sub(frames) >= 30
                    && now.saturating_sub(at) >= 500_000_000
            }
            None => is_keyframe,
        };
        if !due {
            return;
        }
        self.last_statistics = Some((self.statistics_encoded_frame_count, now));
        self.callbacks.emit(AndroidScreenStreamSourceEvent::Statistics(Box::new(self.metrics.snapshot(epoch))));
    }

    fn emit_visual(&self, geometry: ScreenGeometry) {
        let Some(picture) = &self.last_picture else { return };
        match AndroidEmulatorFrameConverter::luma(picture.as_ref()) {
            Ok(luma) => self.callbacks.emit(AndroidScreenStreamSourceEvent::Visual(AndroidScreenStreamVisualFrame {
                captured_at_monotonic_nanoseconds: self.dependencies.clock.now(),
                geometry,
                luma,
            })),
            Err(error) => STREAM.debug(
                "android_emulator_visual_sample_failed",
                &[("serial", self.serial()), ("cause", LogValue::private(error))],
            ),
        }
    }

    async fn shutdown(&mut self) -> SessionTeardownReport {
        if let Some(encoder) = self.encoder.take() {
            encoder.session.close();
        }
        self.metrics.set_active_source(false);
        self.metrics.set_active_encoder(false);
        self.metrics.set_encode_in_flight(false);
        self.last_picture = None;
        self.last_frame = None;
        let mapping = self.mapping.take();
        let remove = || match &mapping {
            Some(mapping) => mapping.remove(),
            None => AndroidEmulatorFrameFile::remove_file(&self.dependencies.mapping_path),
        };
        absence_report(removed(remove).await)
    }
}

/// Nothing but zeros: a file nobody wrote, or a black screen.
fn is_blank(pixels: &[u8]) -> bool {
    pixels.iter().all(|byte| *byte == 0)
}

fn pictures_same_shape(one: &AndroidEmulatorScreenFrame, other: &AndroidEmulatorScreenFrame) -> bool {
    one.width == other.width
        && one.height == other.height
        && one.rotation == other.rotation
        && one.format == other.format
}

/// A screenshot at the stream's scale and format.
async fn take_screenshot(
    dependencies: &AndroidEmulatorScreenStreamDependencies,
) -> TrailResult<AndroidEmulatorScreenFrame> {
    let size = dependencies.configuration.maximum_size;
    (dependencies.connection)()?.screenshot(AndroidEmulatorScreenPixelFormat::Rgb888, size, size, 0).await
}

/// 0×0 while the display is inactive (a folding panel, the screen off).
fn is_empty_frame(frame: &AndroidEmulatorScreenFrame) -> bool {
    frame.width == 0 || frame.height == 0
}

/// A screenshot, compared by the pipeline with its last frame.
async fn probe_screen(
    dependencies: &AndroidEmulatorScreenStreamDependencies,
    commands: mpsc::UnboundedSender<Command>,
) -> Option<ProbeVerdict> {
    let shot = match take_screenshot(dependencies).await {
        Ok(shot) => shot,
        Err(error) => {
            STREAM.debug(
                "android_emulator_stall_probe_failed",
                &[("serial", LogValue::private(&dependencies.serial)), ("cause", LogValue::private(error))],
            );
            return None;
        }
    };
    let (reply, verdict) = oneshot::channel();
    commands.send(Command::Probe(shot, reply)).ok()?;
    // A pipeline that ended drops the reply.
    verdict.await.ok().flatten()
}

/// Re-reads the interface rotation on every configuration change the guest logs. A log stream that
/// dies is reopened (debug-logged): the mirror keeps the frame's own rotation meanwhile.
async fn watch_rotation(
    dependencies: AndroidEmulatorScreenStreamDependencies,
    commands: mpsc::UnboundedSender<Command>,
) {
    let serial = || LogValue::private(&dependencies.serial);
    loop {
        match dependencies.rotation_signal.changes().await {
            Ok(mut changes) => {
                if let Err(error) = follow_rotation(changes.as_mut(), &dependencies, &commands).await {
                    STREAM.debug(
                        "android_emulator_rotation_signal_failed",
                        &[("serial", serial()), ("cause", LogValue::private(error))],
                    );
                }
                changes.close().await;
            }
            Err(error) => STREAM.debug(
                "android_emulator_rotation_signal_failed",
                &[("serial", serial()), ("cause", LogValue::private(error))],
            ),
        }
        dependencies.clock.sleep_for(Duration::from_secs(1)).await;
    }
}

async fn follow_rotation(
    changes: &mut dyn AndroidDisplayRotationChanges,
    dependencies: &AndroidEmulatorScreenStreamDependencies,
    commands: &mpsc::UnboundedSender<Command>,
) -> TrailResult<()> {
    while changes.next().await?.is_some() {
        match (dependencies.read_rotation)().await {
            // A closed channel means the pipeline is gone and this task is about to be cancelled.
            Ok(rotation) => {
                let _ = commands.send(Command::Rotation(rotation));
            }
            Err(error) => STREAM.debug(
                "android_emulator_rotation_read_failed",
                &[("serial", LogValue::private(&dependencies.serial)), ("cause", LogValue::private(error))],
            ),
        }
    }
    Ok(())
}

/// The folder of the frames file. On Linux it is one the Emulator takes, which may be under `/tmp`:
/// the screen is in that file, so a folder another user could tamper with is refused.
/// On Windows only this user, the system and the administrators can open it.
fn prepare_directory(directory: &std::path::Path) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    return std::fs::create_dir_all(directory);
    #[cfg(not(target_os = "macos"))]
    {
        #[cfg(target_os = "linux")]
        let prepared = trail_host::secure_fs::create_directory_in_shared_place(directory);
        #[cfg(not(target_os = "linux"))]
        let prepared = trail_host::secure_fs::create_private_directory(directory);
        prepared.map_err(|error| match error {
            trail_host::HostError::Io { source, .. } => source,
            other => std::io::Error::other(other),
        })
    }
}

#[cfg(all(test, windows))]
mod tests {
    use std::os::windows::fs::OpenOptionsExt as _;

    use super::*;

    #[tokio::test]
    async fn a_teardown_waits_for_the_emulator_to_close_the_frames_file() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("emulator.frames");
        let frames = AndroidEmulatorFrameFile::create(&path, 4).unwrap();
        // For reading and writing by others, never for deletion, as the Emulator has it.
        let held = std::fs::OpenOptions::new().read(true).share_mode(1 | 2).open(&path).unwrap();
        assert!(!frames.remove());
        let release = async {
            tokio::time::sleep(RELEASE_INTERVAL * 2).await;
            drop(held);
        };
        let (removed, ()) = tokio::join!(removed(|| frames.remove()), release);
        assert!(removed);
        assert!(!path.exists());
    }
}
