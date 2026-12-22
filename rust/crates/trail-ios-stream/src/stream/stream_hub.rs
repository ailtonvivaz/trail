//! Owns the single framebuffer source and H.264 encoder of one Session generation. All media work
//! is serialized on the media queue; the mutex only protects short state handoffs.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use dispatch2::{DispatchQoS, DispatchQueue, DispatchQueueAttr};
use tokio::sync::oneshot;
use trail_android_stream::H264EncoderConfiguration;
use trail_base::{
    ContinuousRuntimeClock, EventSender, EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_runtime::{
    PlatformScreenVideoRecording, PlatformVisualObservationSubscription, PlatformVisualSample, ScreenGeometry,
    ScreenPixelSize, ScreenStreamEpoch, ScreenStreamWatchdog,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamProducerMetricsRecorder,
    ScreenStreamProducerStatistics, ScreenStreamStatistics,
};

use super::companion_track::IosSimulatorCompanionTrack;
use super::framebuffer::{CallbackQueue, IosSimulatorFramebuffer, IosSimulatorFramebufferSourcing};
use super::framebuffer_source::IosSimulatorFramebufferSource;
use super::h264_encoder::{IosSimulatorH264Encoder, IosSimulatorH264Encoding, VideoToolboxCompressionSessions};
use super::mailbox::{BoundedScreenStreamMailbox, MailboxMetricsDiagnostics};
use super::simulator_kit_backend::SimulatorKitFramebufferBackend;
use crate::video::IosSimulatorVideoRecorder;
use trail_screen_recording::ScreenVideoSoundFiles;

/// Asks for the lit panel's geometry again.
pub type DisplayResolver = Arc<
    dyn Fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = TrailResult<ScreenGeometry>> + Send>> + Send + Sync,
>;
pub type PanelDrawObserver = Arc<dyn Fn(ScreenPixelSize) + Send + Sync>;

pub trait IosSimulatorStreamHubbing: Send + Sync {
    fn open_screen_stream(&self, geometry: ScreenGeometry) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>>;

    fn open_visual_observation(
        &self,
        geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>>;

    /// A signal per framebuffer frame (SimulatorKit's damage callback: only when something on
    /// screen was redrawn), nothing encoded. Keeps the source running while the stream is
    /// consumed; it ends when the hub stops.
    fn open_frame_changes(&self, geometry: ScreenGeometry) -> TrailResult<EventStream<()>> {
        let _ = geometry;
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "This screen source does not signal frames."))
    }

    /// Geometry of the latest framebuffer frame, when the source is running.
    fn current_geometry(&self) -> Option<ScreenGeometry>;

    /// Source of truth for the lit panel of a multi-panel device; the hub asks it again when an
    /// unselected panel draws or after an explicit fold change.
    fn set_display_resolver(&self, resolver: DisplayResolver) {
        let _ = resolver;
    }

    /// Notified when an unselected integrated panel draws a live framebuffer frame, carrying that
    /// panel's framebuffer pixel size so the lit-panel settle machine can switch without waiting
    /// for CoreDevice's lagging `Display.active` report.
    fn set_unselected_panel_draw_observer(&self, observer: Option<PanelDrawObserver>) {
        let _ = observer;
    }

    /// Re-resolves the lit panel now (after a fold change the caller performed).
    fn invalidate_active_display(&self) {}

    /// Records every panel into `directory` until the video stops; keeps the source running
    /// without a stream subscriber. `sound_of_udid` is the simulator whose sound the video
    /// records (`None` = no sound).
    fn open_clip(
        &self,
        geometry: ScreenGeometry,
        directory: &Path,
        sound_of_udid: Option<&str>,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        let _ = (geometry, directory, sound_of_udid);
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "This screen source cannot record a video.")
            .detail("capability", "screenVideo"))
    }

    /// A foldable's hinge reading, for the videos recording now.
    fn record_hinge(&self, degrees: f64) {
        let _ = degrees;
    }

    fn shutdown(&self);
}

pub trait IosSimulatorH264EncoderFactory: Send + Sync {
    /// `width` x `height` is the source framebuffer; the encoder turns each frame clockwise by
    /// `quarter_turns` before encoding.
    fn make_encoder(
        &self,
        media_queue: &CallbackQueue,
        width: usize,
        height: usize,
        quarter_turns: i64,
        metrics: Arc<ScreenStreamProducerMetricsRecorder>,
        clock: SharedClock,
    ) -> TrailResult<Arc<dyn IosSimulatorH264Encoding>>;
}

pub struct DefaultIosSimulatorH264EncoderFactory {
    pub sessions: VideoToolboxCompressionSessions,
}

impl IosSimulatorH264EncoderFactory for DefaultIosSimulatorH264EncoderFactory {
    fn make_encoder(
        &self,
        media_queue: &CallbackQueue,
        width: usize,
        height: usize,
        quarter_turns: i64,
        metrics: Arc<ScreenStreamProducerMetricsRecorder>,
        clock: SharedClock,
    ) -> TrailResult<Arc<dyn IosSimulatorH264Encoding>> {
        Ok(Arc::new(IosSimulatorH264Encoder::new(
            media_queue,
            width,
            height,
            quarter_turns,
            &H264EncoderConfiguration::default(),
            metrics,
            clock,
            &self.sessions,
        )?))
    }
}

#[derive(Debug, Clone)]
pub struct HubMetricsDiagnostics {
    pub producer: ScreenStreamProducerStatistics,
    pub subscribers: Vec<MailboxMetricsDiagnostics>,
}

pub(super) type VisualWaiter = (u64, oneshot::Sender<TrailResult<PlatformVisualSample>>);

pub(super) struct VisualOwner {
    pub(super) minimum_sequence: u64,
    pub(super) waiter: Option<VisualWaiter>,
}

#[derive(Clone)]
pub(super) struct PendingFrame {
    pub(super) frame: IosSimulatorFramebuffer,
    pub(super) geometry: ScreenGeometry,
    /// Clockwise quarter turns that bring this frame upright before it is encoded.
    pub(super) quarter_turns: i64,
    pub(super) epoch: ScreenStreamEpoch,
    pub(super) sequence: u64,
}

pub(super) struct State {
    pub(super) display_resolver: Option<DisplayResolver>,
    pub(super) panel_draw_observer: Option<PanelDrawObserver>,
    pub(super) last_panel_draw: Option<(ScreenPixelSize, u64)>,
    pub(super) display_resolution_in_flight: bool,
    pub(super) display_resolution_pending: bool,
    pub(super) last_display_resolution_at: Option<u64>,
    pub(super) stopped: bool,
    pub(super) terminal_error: Option<TrailError>,
    pub(super) source_running: bool,
    pub(super) declared_geometry: Option<ScreenGeometry>,
    pub(super) current_geometry: Option<ScreenGeometry>,
    pub(super) quarter_turns: i64,
    pub(super) epoch_raw_value: u64,
    pub(super) frame_sequence: u64,
    pub(super) encoded_chunk_sequence: u64,
    pub(super) video_mailboxes: HashMap<u64, Arc<BoundedScreenStreamMailbox>>,
    pub(super) visual_owners: HashMap<u64, VisualOwner>,
    pub(super) frame_listeners: HashMap<u64, EventSender<()>>,
    pub(super) video_recorders: HashMap<u64, Arc<IosSimulatorVideoRecorder>>,
    pub(super) latest_visual_sample: Option<PlatformVisualSample>,
    pub(super) latest_configuration: Option<EncodedScreenChunk>,
    pub(super) encoder: Option<Arc<dyn IosSimulatorH264Encoding>>,
    pub(super) encoder_generation: u64,
    pub(super) in_flight_encoder_generation: Option<u64>,
    pub(super) pending_frame: Option<PendingFrame>,
    pub(super) force_keyframe: bool,
    /// One bounded follow-up IDR is required after a requested synchronization point so
    /// single-frame hardware decoders can emit while the screen is otherwise completely idle.
    pub(super) force_keyframe_needs_confirmation: bool,
    pub(super) keyframe_capture_requested: bool,
    pub(super) encoded_frame_count: u64,
    pub(super) last_statistics_encoded_frame_count: u64,
    pub(super) last_statistics_at: Option<u64>,
    pub(super) emitted_initial_statistics: bool,
    pub(super) selected_native_size: Option<ScreenPixelSize>,
    /// Watches the running source for a frame silence that is a stall, not a still screen.
    pub(super) watchdog: Option<Arc<ScreenStreamWatchdog>>,
    next_identifier: u64,
}

impl State {
    pub(super) fn identifier(&mut self) -> u64 {
        self.next_identifier += 1;
        self.next_identifier
    }
}

impl Default for State {
    fn default() -> Self {
        Self {
            display_resolver: None,
            panel_draw_observer: None,
            last_panel_draw: None,
            display_resolution_in_flight: false,
            display_resolution_pending: false,
            last_display_resolution_at: None,
            stopped: false,
            terminal_error: None,
            source_running: false,
            declared_geometry: None,
            current_geometry: None,
            quarter_turns: 0,
            epoch_raw_value: 0,
            frame_sequence: 0,
            encoded_chunk_sequence: 0,
            video_mailboxes: HashMap::new(),
            visual_owners: HashMap::new(),
            frame_listeners: HashMap::new(),
            video_recorders: HashMap::new(),
            latest_visual_sample: None,
            latest_configuration: None,
            encoder: None,
            encoder_generation: 0,
            in_flight_encoder_generation: None,
            pending_frame: None,
            force_keyframe: true,
            force_keyframe_needs_confirmation: true,
            keyframe_capture_requested: false,
            encoded_frame_count: 0,
            last_statistics_encoded_frame_count: 0,
            last_statistics_at: None,
            emitted_initial_statistics: false,
            selected_native_size: None,
            watchdog: None,
            next_identifier: 0,
        }
    }
}

pub(super) struct HubCore {
    pub(super) media_queue: CallbackQueue,
    pub(super) source: Arc<dyn IosSimulatorFramebufferSourcing>,
    pub(super) encoder_factory: Arc<dyn IosSimulatorH264EncoderFactory>,
    pub(super) metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    pub(super) clock: SharedClock,
    pub(super) runtime: tokio::runtime::Handle,
    pub(super) companion: Arc<IosSimulatorCompanionTrack>,
    sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
    state: Mutex<State>,
}

impl HubCore {
    pub(super) fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn on_media_queue<R: Send>(&self, work: impl FnOnce() -> R + Send) -> R {
        let mut result = None;
        self.media_queue.exec_sync(|| result = Some(work()));
        match result {
            Some(result) => result,
            None => unreachable!("a synchronous dispatch runs its work before returning"),
        }
    }
}

pub struct IosSimulatorStreamHub {
    pub(super) core: Arc<HubCore>,
}

/// Everything a hub is made of, so a test can stand in for the framebuffer and the encoder.
pub struct IosSimulatorStreamHubParts {
    pub media_queue: CallbackQueue,
    pub source: Arc<dyn IosSimulatorFramebufferSourcing>,
    pub encoder_factory: Arc<dyn IosSimulatorH264EncoderFactory>,
    pub metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    pub clock: SharedClock,
    /// Runs the watchdog, the display resolver and the videos' work.
    pub runtime: tokio::runtime::Handle,
    /// Writes a video's sound; without it a video that asked for sound has none.
    pub sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
}

/// The serial queue of a device's media work.
pub fn media_queue(label: &str) -> CallbackQueue {
    let attributes = DispatchQueueAttr::with_qos_class(DispatchQueueAttr::SERIAL, DispatchQoS::UserInteractive, 0);
    DispatchQueue::new(label, Some(&attributes))
}

impl IosSimulatorStreamHub {
    pub fn new(
        device_udid: &str,
        runtime: tokio::runtime::Handle,
        sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
    ) -> Self {
        let queue = media_queue(&format!("dev.trail.ios-simulator.stream.{device_udid}"));
        let metrics = Arc::new(ScreenStreamProducerMetricsRecorder::new());
        let clock = ContinuousRuntimeClock::shared();
        let backend = SimulatorKitFramebufferBackend::new(clock.clone(), metrics.clone());
        let source = IosSimulatorFramebufferSource::with_backend(device_udid, queue.clone(), Arc::new(backend));
        Self::with_parts(IosSimulatorStreamHubParts {
            media_queue: queue,
            source: Arc::new(source),
            encoder_factory: Arc::new(DefaultIosSimulatorH264EncoderFactory {
                sessions: VideoToolboxCompressionSessions::new(runtime.clone()),
            }),
            metrics,
            clock,
            runtime,
            sound,
        })
    }

    pub fn with_parts(parts: IosSimulatorStreamHubParts) -> Self {
        let core = Arc::new_cyclic(|weak: &std::sync::Weak<HubCore>| {
            let subscribers = weak.clone();
            let companion = IosSimulatorCompanionTrack::new(
                parts.media_queue.clone(),
                parts.encoder_factory.clone(),
                parts.clock.clone(),
                Box::new(move || {
                    subscribers
                        .upgrade()
                        .map(|core| core.lock().video_mailboxes.values().cloned().collect())
                        .unwrap_or_default()
                }),
            );
            HubCore {
                media_queue: parts.media_queue,
                source: parts.source,
                encoder_factory: parts.encoder_factory,
                metrics: parts.metrics,
                clock: parts.clock,
                runtime: parts.runtime,
                companion,
                sound: parts.sound,
                state: Mutex::default(),
            }
        });
        Self { core }
    }

    pub fn pending_visual_wait_count(&self) -> usize {
        self.core.lock().visual_owners.values().filter(|owner| owner.waiter.is_some()).count()
    }

    pub fn metrics_diagnostics(&self) -> HubMetricsDiagnostics {
        let (epoch, mailboxes) = self.epoch_and_mailboxes();
        // One is always a valid epoch.
        let epoch = ScreenStreamEpoch::new(epoch.max(1));
        HubMetricsDiagnostics {
            producer: epoch.map(|epoch| self.core.metrics.snapshot(epoch)).unwrap_or_default(),
            subscribers: mailboxes.iter().map(|mailbox| mailbox.metrics_diagnostics()).collect(),
        }
    }

    pub fn statistics_snapshots(&self) -> Vec<ScreenStreamStatistics> {
        let sampled_at = self.core.clock.now();
        let (epoch, mailboxes) = self.epoch_and_mailboxes();
        // Zero means no frame yet, and there is nothing to report.
        let Ok(epoch) = ScreenStreamEpoch::new(epoch) else { return Vec::new() };
        let producer = self.core.metrics.snapshot(epoch);
        mailboxes
            .iter()
            .map(|mailbox| ScreenStreamStatistics::new(sampled_at, epoch, producer, mailbox.statistics_snapshot()))
            .collect()
    }

    fn epoch_and_mailboxes(&self) -> (u64, Vec<Arc<BoundedScreenStreamMailbox>>) {
        let state = self.core.lock();
        (state.epoch_raw_value, state.video_mailboxes.values().cloned().collect())
    }
}

impl IosSimulatorStreamHubbing for IosSimulatorStreamHub {
    fn open_screen_stream(&self, geometry: ScreenGeometry) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.core.on_media_queue(|| HubCore::open_screen_stream(&self.core, geometry))
    }

    fn open_visual_observation(
        &self,
        geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        self.core.on_media_queue(|| HubCore::open_visual_observation(&self.core, geometry))
    }

    fn open_frame_changes(&self, geometry: ScreenGeometry) -> TrailResult<EventStream<()>> {
        self.core.on_media_queue(|| HubCore::open_frame_changes(&self.core, geometry))
    }

    fn current_geometry(&self) -> Option<ScreenGeometry> {
        let state = self.core.lock();
        if state.source_running { state.current_geometry } else { None }
    }

    fn set_display_resolver(&self, resolver: DisplayResolver) {
        self.core.lock().display_resolver = Some(resolver);
    }

    fn set_unselected_panel_draw_observer(&self, observer: Option<PanelDrawObserver>) {
        let mut state = self.core.lock();
        state.panel_draw_observer = observer;
        state.last_panel_draw = None;
    }

    fn invalidate_active_display(&self) {
        HubCore::request_display_resolution(&self.core, true);
    }

    fn open_clip(
        &self,
        geometry: ScreenGeometry,
        directory: &Path,
        sound_of_udid: Option<&str>,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        let sound = self.core.sound.clone();
        self.core
            .on_media_queue(|| HubCore::open_clip(&self.core, geometry, directory, sound_of_udid, sound))
            .map(|recorder| recorder as Arc<dyn PlatformScreenVideoRecording>)
    }

    fn record_hinge(&self, degrees: f64) {
        let at = self.core.clock.now();
        let recorders: Vec<_> = self.core.lock().video_recorders.values().cloned().collect();
        for recorder in recorders {
            recorder.record_hinge(degrees, at);
        }
    }

    fn shutdown(&self) {
        self.core.on_media_queue(|| self.core.finish(None));
    }
}
