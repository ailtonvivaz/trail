//! Lazy scrcpy producer used by the screen stream hub.
//!
//! The source starts the server in forward mode, opens the video and control sockets in scrcpy
//! order through the adb server (no host port), and emits parser results from one read loop. The
//! Runner Session is independent: a stream bootstrap failure ends only this source.

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use trail_android::command::CommandResult;
use trail_android::log::STREAM;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, FrameEvidence, ScreenGeometry, ScreenOrientation, ScreenPixelSize, ScreenRect,
    ScreenStreamStallTiming, SessionTeardownReport,
};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamFormat};

use super::android_h264_annex_b_converter::AndroidH264AnnexBConverter;
use super::android_scrcpy_dependencies::{
    AndroidScrcpyArtifactProvider, AndroidScrcpyProcessFactory,
    AndroidScrcpyTunnelFactory,
};
use super::android_scrcpy_parser::AndroidScrcpyParser;
use super::android_scrcpy_process::AndroidScrcpyLaunchConfiguration;
use super::android_scrcpy_protocol::{AndroidScrcpyParserEvent, AndroidScrcpyParserLimits, AndroidScrcpySessionGeometry};
use super::android_scrcpy_source_error::AndroidScrcpySourceError;
use super::android_scrcpy_source_resources::AndroidScrcpySourceResources;
use super::android_scrcpy_tunnel::AndroidScrcpyStreamSocket;
use crate::shared::{
    AndroidGeometryResolver, AndroidScreenStreamEventHandler, AndroidScreenStreamPacket, AndroidScreenStreamSourceEvent,
    AndroidScreenStreamSourcing, AndroidScreenStreamTerminalHandler, AndroidScreenStreamVisualFrame,
    AndroidStreamControlTarget, AndroidStreamGeometry, AndroidStreamSourceCallbacks, ScreenStreamWatchdog,
    stall_reason_name,
};

pub type AndroidScrcpyVisualSampler = Arc<
    dyn Fn(ScreenGeometry) -> BoxFuture<'static, TrailResult<AndroidScreenStreamVisualFrame>> + Send + Sync,
>;
pub type AndroidScrcpyGeometryResolver =
    Arc<dyn Fn(AndroidScrcpySessionGeometry, ScreenGeometry) -> TrailResult<ScreenGeometry> + Send + Sync>;

/// What one producer is built from.
#[derive(Clone)]
pub struct AndroidScrcpyScreenStreamDependencies {
    pub adb_path: PathBuf,
    pub serial: String,
    pub session_id: u32,
    pub maximum_size: i64,
    pub maximum_frames_per_second: i64,
    pub video_bit_rate: i64,
    pub startup_timeout: Duration,
    pub reset_video_timeout: Duration,
    pub artifact_provider: AndroidScrcpyArtifactProvider,
    pub tunnel_factory: AndroidScrcpyTunnelFactory,
    pub process_factory: AndroidScrcpyProcessFactory,
    pub geometry_resolver: AndroidScrcpyGeometryResolver,
    /// The device's current geometry, display included, as the Session reports it. A foldable
    /// changes size, density and lit panel under a running stream, so the source asks once per
    /// session packet (a fold or a quarter turn) instead of trusting the geometry it was opened
    /// with. `None` on a device whose geometry cannot change this way.
    pub live_geometry: Option<AndroidGeometryResolver>,
    pub visual_sampler: Option<AndroidScrcpyVisualSampler>,
    pub clock: SharedClock,
}

impl AndroidScrcpyScreenStreamDependencies {
    pub const STARTUP_TIMEOUT: Duration = Duration::from_secs(10);
    pub const RESET_VIDEO_TIMEOUT: Duration = Duration::from_secs(2);

    /// The geometry of the encoded size, keeping what the declared one says about the screen.
    pub fn encoded_geometry_resolver() -> AndroidScrcpyGeometryResolver {
        Arc::new(|session, declared| {
            AndroidStreamGeometry::encoded(session.pixel_width, session.pixel_height, &declared)
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
enum Phase {
    #[default]
    Idle,
    Running,
    Stopped,
}

#[derive(Clone, Copy)]
struct VisualGeometry {
    capture: ScreenGeometry,
    emitted: ScreenGeometry,
}

#[derive(Default)]
struct State {
    phase: Phase,
    callbacks: Option<Arc<AndroidStreamSourceCallbacks>>,
    cancel: Option<oneshot::Sender<()>>,
    task: Option<Shared<BoxFuture<'static, ()>>>,
    declared_geometry: Option<ScreenGeometry>,
    video_geometry: Option<ScreenGeometry>,
    capture_geometry: Option<ScreenGeometry>,
    visual_sample_in_flight: bool,
    visual_sample_pending: bool,
    visual_sample_generation: u64,
    visual_sample_task: Option<JoinHandle<()>>,
    media_synchronized: bool,
}

struct Inner {
    dependencies: AndroidScrcpyScreenStreamDependencies,
    resources: AndroidScrcpySourceResources,
    converter: AndroidH264AnnexBConverter,
    /// Startup operations still running, so a stop can tell that one may still acquire something.
    startup_operations: AtomicUsize,
    state: Mutex<State>,
    weak: Weak<Inner>,
}

pub struct AndroidScrcpyScreenStreamSource {
    inner: Arc<Inner>,
}

impl AndroidScrcpyScreenStreamSource {
    pub fn new(dependencies: AndroidScrcpyScreenStreamDependencies) -> Self {
        let inner = Arc::new_cyclic(|weak| Inner {
            resources: AndroidScrcpySourceResources::new(
                dependencies.clock.clone(),
                dependencies.reset_video_timeout,
            ),
            converter: AndroidH264AnnexBConverter::default(),
            startup_operations: AtomicUsize::new(0),
            state: Mutex::default(),
            weak: weak.clone(),
            dependencies,
        });
        Self { inner }
    }
}

/// A source nobody holds releases what it acquired.
impl Drop for AndroidScrcpyScreenStreamSource {
    fn drop(&mut self) {
        let cancel = self.inner.lock().cancel.take();
        if let Some(cancel) = cancel {
            // A task that already ended has nothing to cancel.
            let _ = cancel.send(());
        }
    }
}

#[async_trait]
impl AndroidScreenStreamSourcing for AndroidScrcpyScreenStreamSource {
    fn start(
        &self,
        declared_geometry: ScreenGeometry,
        on_event: AndroidScreenStreamEventHandler,
        on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()> {
        let callbacks = Arc::new(AndroidStreamSourceCallbacks::new(on_event, on_terminal));
        let mut state = self.inner.lock();
        if state.phase != Phase::Idle {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "The Android scrcpy stream source may only be started once.",
            ));
        }
        state.phase = Phase::Running;
        state.declared_geometry = Some(declared_geometry);
        state.callbacks = Some(callbacks);
        let (cancel, cancelled) = oneshot::channel();
        let inner = self.inner.clone();
        let task = tokio::spawn(async move { inner.run(cancelled).await });
        state.cancel = Some(cancel);
        state.task = Some(
            task.map(|result| {
                if let Err(error) = result {
                    STREAM.debug("scrcpy producer task failed", &[("cause", LogValue::private(error))]);
                }
            })
            .boxed()
            .shared(),
        );
        Ok(())
    }

    fn request_keyframe(&self) {
        let satisfied_by_initial_sync = {
            let state = self.inner.lock();
            state.phase == Phase::Running && !state.media_synchronized
        };
        self.inner.resources.request_reset_video(satisfied_by_initial_sync);
    }

    fn request_visual_sample(&self) {
        self.inner.request_visual_sample();
    }

    /// Polls (20 ms) until the control socket is connected and the first session packet told the
    /// video size, bounded by the producer's startup deadline: it runs once per producer start.
    async fn control_target(&self) -> TrailResult<AndroidStreamControlTarget> {
        let inner = &self.inner;
        let clock = &inner.dependencies.clock;
        let deadline = monotonic_deadline(inner.dependencies.startup_timeout, clock.now());
        loop {
            let (phase, video_pixel_size) = {
                let state = inner.lock();
                (state.phase, state.video_geometry.and_then(|geometry| geometry.pixel_size))
            };
            if phase == Phase::Stopped {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android scrcpy producer stopped before its control channel was ready.",
                )
                .retryable(true)
                .detail("operation", "android-scrcpy-control"));
            }
            if let (Some(video_pixel_size), Some(channel)) = (video_pixel_size, inner.resources.control_channel()) {
                let resources = inner.resources.clone();
                return Ok(AndroidStreamControlTarget {
                    video_pixel_size,
                    channel,
                    send: Arc::new(move |messages| {
                        let resources = resources.clone();
                        async move { resources.write_control(messages).await }.boxed()
                    }),
                });
            }
            let now = clock.now();
            if now >= deadline {
                return Err(startup_timeout("control_channel"));
            }
            clock.sleep_until(deadline.min(now.wrapping_add(20_000_000))).await;
        }
    }

    async fn stop(&self) -> SessionTeardownReport {
        self.inner.stop().await
    }

    async fn recover_absence(&self, guest_serial: Option<String>) -> SessionTeardownReport {
        let report = self.inner.stop().await;
        // Recovery caches a successful audit. It must see every acquired resource.
        if self.inner.startup_operations.load(Ordering::SeqCst) != 0 {
            return report;
        }
        self.inner.resources.recover_absence(guest_serial).await
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn stop(&self) -> SessionTeardownReport {
        let (task, visual, callbacks, cancel) = {
            let mut state = self.lock();
            if state.phase != Phase::Stopped {
                state.phase = Phase::Stopped;
            }
            (state.task.clone(), state.visual_sample_task.take(), state.callbacks.take(), state.cancel.take())
        };
        if let Some(cancel) = cancel {
            // A task that already ended has nothing to cancel.
            let _ = cancel.send(());
        }
        if let Some(visual) = &visual {
            visual.abort();
        }
        if let Some(callbacks) = callbacks {
            callbacks.stop();
        }
        self.resources.shutdown().await;
        if let Some(task) = task {
            task.await;
        }
        if let Some(visual) = visual {
            // Aborted or finished, both are over.
            let _ = visual.await;
        }
        // An operation that finishes late may still install and close its result. Look at the
        // count before reading the failures, so a late close cannot fall between the two reads.
        let pending = self.startup_operations.load(Ordering::SeqCst) > 0;
        let report = self.resources.final_report().await;
        if pending { pending_startup_report(report) } else { report }
    }

    async fn run(&self, cancelled: oneshot::Receiver<()>) {
        let outcome = tokio::select! {
            biased;
            _ = cancelled => None,
            result = self.produce() => Some(result),
        };
        let error = match outcome {
            Some(Err(error)) => error,
            // `produce` only returns with an error; a cancelled producer just cleans up.
            Some(Ok(())) | None => {
                STREAM.debug("scrcpy producer cancelled", &[]);
                self.resources.shutdown().await;
                return;
            }
        };
        STREAM.debug("scrcpy producer failed", &[("cause", LogValue::private(&error))]);
        self.resources.record_setup_failure(&error);
        self.resources.shutdown().await;
        self.fail(error.into_trail_error("The Android scrcpy stream producer terminated.")).await;
    }

    async fn produce(&self) -> Result<(), AndroidScrcpySourceError> {
        let dependencies = &self.dependencies;
        let deadline = monotonic_deadline(dependencies.startup_timeout, dependencies.clock.now());
        let artifact_provider = dependencies.artifact_provider.clone();
        let artifact = self
            .startup_operation(
                "artifact",
                deadline,
                None,
                async move { artifact_provider().await.map_err(AndroidScrcpySourceError::from) },
                |_| async {}.boxed(),
            )
            .await?;

        let configuration = AndroidScrcpyLaunchConfiguration::new(
            dependencies.adb_path.clone(),
            dependencies.serial.clone(),
            artifact.file_path,
            dependencies.session_id,
            dependencies.maximum_size,
            dependencies.maximum_frames_per_second,
            dependencies.video_bit_rate,
            super::android_scrcpy_process::AndroidScrcpyRole::Mirror,
        )?;
        let socket_name = configuration.socket_name();
        let process_factory = dependencies.process_factory.clone();
        let resources = self.resources.clone();
        let process = self
            .startup_operation("process", deadline, None, process_factory(configuration), move |process| {
                let resources = resources.clone();
                async move { resources.install_process(process).await }.boxed()
            })
            .await?;
        self.resources.install_process(process.clone()).await;

        let resources = self.resources.clone();
        let tunnel = self
            .startup_operation(
                "tunnel",
                deadline,
                None,
                (dependencies.tunnel_factory)(dependencies.serial.clone(), socket_name),
                move |tunnel| {
                    let resources = resources.clone();
                    async move { resources.install_tunnel(tunnel).await }.boxed()
                },
            )
            .await?;
        self.resources.install_tunnel(tunnel.clone()).await;

        let exit: ProcessExit = async move { process.wait_for_exit().await }.boxed().shared();
        let connect = || {
            let tunnel = tunnel.clone();
            async move { tunnel.connect().await.map_err(AndroidScrcpySourceError::from) }
        };
        let resources = self.resources.clone();
        let video = self
            .startup_operation("video_socket", deadline, Some(exit.clone()), connect(), move |video| {
                let resources = resources.clone();
                async move { resources.install_video(video).await }.boxed()
            })
            .await?;
        self.resources.install_video(video.clone()).await;
        let resources = self.resources.clone();
        let control = self
            .startup_operation("control_socket", deadline, Some(exit.clone()), connect(), move |control| {
                let resources = resources.clone();
                async move { resources.install_control(control).await }.boxed()
            })
            .await?;
        self.resources.install_control(control).await;

        self.supervise(video, exit).await
    }

    async fn supervise(
        &self,
        video: Arc<dyn AndroidScrcpyStreamSocket>,
        exit: ProcessExit,
    ) -> Result<(), AndroidScrcpySourceError> {
        // Frame-silence watchdog. scrcpy sends nothing for a still screen either, so the read has
        // no short timeout: after a long silence the probe is a keyframe request (RESET_VIDEO,
        // answered by any packet even on a still screen); no packet in time ends the producer with
        // a retryable error and the client reconnects.
        let probed = self.weak.clone();
        let restarted = self.weak.clone();
        let watchdog = ScreenStreamWatchdog::new(
            ScreenStreamStallTiming::ANDROID_SCRCPY,
            self.dependencies.clock.clone(),
            Arc::new(move || {
                if let Some(inner) = probed.upgrade() {
                    let satisfied = {
                        let state = inner.lock();
                        state.phase == Phase::Running && !state.media_synchronized
                    };
                    inner.resources.request_reset_video(satisfied);
                }
                futures_util::future::ready(None).boxed()
            }),
            Arc::new(move |reason| {
                let Some(inner) = restarted.upgrade() else { return };
                STREAM.debug(
                    "scrcpy stream restart",
                    &[("reason", LogValue::public(stall_reason_name(reason)))],
                );
                tokio::spawn(async move {
                    inner
                        .fail(
                            TrailError::new(
                                TrailErrorCode::HostTransportUnavailable,
                                "The Android scrcpy video stream stalled.",
                            )
                            .retryable(true)
                            .detail("cause", stall_reason_name(reason)),
                        )
                        .await;
                });
            }),
        );
        watchdog.start();
        let unavailable = |message: String| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
        };
        let ended: Result<(), AndroidScrcpySourceError> = tokio::select! {
            biased;
            result = self.read_video(video.as_ref(), &watchdog) => match result {
                Ok(()) => Err(unavailable("The Android scrcpy video socket reached EOF.".to_owned()).into()),
                Err(error) => Err(error),
            },
            result = exit => Err(match result {
                Ok(result) => unavailable(format!(
                    "The Android scrcpy process exited: {}.",
                    termination(&result)
                )),
                Err(error) => error,
            }
            .into()),
            failure = self.resources.next_control_failure() => match failure {
                Some(failure) => Err(failure.into()),
                None => Ok(()),
            },
        };
        watchdog.stop();
        ended
    }

    async fn read_video(
        &self,
        socket: &dyn AndroidScrcpyStreamSocket,
        watchdog: &ScreenStreamWatchdog,
    ) -> Result<(), AndroidScrcpySourceError> {
        let mut parser = AndroidScrcpyParser::new(AndroidScrcpyParserLimits::PRODUCTION)?;
        let mut geometry = None;
        loop {
            let bytes = socket.read(64 * 1_024).await?;
            if bytes.is_empty() {
                return Ok(());
            }
            for event in parser.feed(&bytes)? {
                match event {
                    AndroidScrcpyParserEvent::Metadata(_) => {}
                    AndroidScrcpyParserEvent::Session(session) => {
                        geometry = Some(self.accept_session(session).await?);
                    }
                    AndroidScrcpyParserEvent::Video(packet) => {
                        watchdog.note_frame(FrameEvidence::Liveness);
                        let Some(geometry) = geometry else {
                            return Err(protocol_mismatch("scrcpy emitted video before session geometry.").into());
                        };
                        let payload = self.converter.convert(packet.kind, &packet.payload)?;
                        // Startup forensics: configuration and keyframe hand-off only, never
                        // deltas.
                        let traced = packet.kind != ScreenStreamChunkKind::Delta;
                        if traced {
                            STREAM.debug(
                                "scrcpy emit begin",
                                &[
                                    ("kind", LogValue::public(packet.kind.as_str())),
                                    ("bytes", LogValue::public(packet.payload.len())),
                                ],
                            );
                        }
                        self.emit(AndroidScreenStreamSourceEvent::Packet(AndroidScreenStreamPacket {
                            kind: packet.kind,
                            format: ScreenStreamFormat::Avcc,
                            captured_at_monotonic_nanoseconds: self.dependencies.clock.now(),
                            geometry,
                            payload,
                        }));
                        // The startup configuration and IDR are themselves the first
                        // synchronization point. A pending RESET_VIDEO may be sent only after the
                        // IDR was admitted; its write runs apart, so control backpressure never
                        // stalls ingestion.
                        if packet.kind == ScreenStreamChunkKind::Keyframe {
                            let first = {
                                let mut state = self.lock();
                                !std::mem::replace(&mut state.media_synchronized, true)
                            };
                            self.resources.mark_media_synchronized(first);
                        }
                    }
                }
            }
        }
    }

    /// A session packet: the video has a new size. Resolves the geometry it shows and starts the
    /// visual sample that was waiting for one.
    async fn accept_session(&self, session: AndroidScrcpySessionGeometry) -> TrailResult<ScreenGeometry> {
        STREAM.debug(
            "scrcpy session",
            &[
                ("width", LogValue::public(session.pixel_width)),
                ("height", LogValue::public(session.pixel_height)),
            ],
        );
        let Some(opened_with) = self.lock().declared_geometry else {
            return Err(protocol_mismatch("scrcpy started without declared Runner geometry."));
        };
        let declared = self.current_declared_geometry(opened_with, session).await;
        let video = (self.dependencies.geometry_resolver)(session, declared)?;
        let capture = capture_geometry(session, declared)?;
        let should_sample = {
            let mut state = self.lock();
            state.video_geometry = Some(video);
            state.capture_geometry = Some(capture);
            let due = state.visual_sample_pending && !state.visual_sample_in_flight;
            if due {
                state.visual_sample_pending = false;
                state.visual_sample_in_flight = true;
            }
            due
        };
        if should_sample && let Some(sampler) = &self.dependencies.visual_sampler {
            self.start_visual_sample(sampler.clone(), VisualGeometry { capture, emitted: video });
        }
        Ok(video)
    }

    /// Runs `operation` against the startup deadline and, once the server runs, its exit. The
    /// operation has a task of its own: what it acquires after the producer gave up is released
    /// through `cleanup_late_value`.
    async fn startup_operation<T: Send + 'static>(
        &self,
        label: &'static str,
        deadline: u64,
        exit: Option<ProcessExit>,
        operation: impl Future<Output = Result<T, AndroidScrcpySourceError>> + Send + 'static,
        cleanup_late_value: impl FnOnce(T) -> BoxFuture<'static, ()> + Send + 'static,
    ) -> Result<T, AndroidScrcpySourceError> {
        STREAM.debug("scrcpy startup begin", &[("stage", LogValue::public(label))]);
        let (sender, receiver) = oneshot::channel();
        let Some(inner) = self.weak.upgrade() else {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "The scrcpy producer is gone.").into());
        };
        inner.startup_operations.fetch_add(1, Ordering::SeqCst);
        tokio::spawn(async move {
            let result = operation.await;
            if let Err(Ok(value)) = sender.send(result) {
                cleanup_late_value(value).await;
            }
            inner.startup_operations.fetch_sub(1, Ordering::SeqCst);
        });
        let exited = async {
            match exit {
                Some(exit) => exit.await,
                None => std::future::pending().await,
            }
        };
        let outcome = tokio::select! {
            biased;
            result = receiver => result.unwrap_or_else(|_| {
                Err(AndroidScrcpySourceError::Transport(format!("{label} did not complete")))
            }),
            () = self.dependencies.clock.sleep_until(deadline) => Err(startup_timeout(label).into()),
            result = exited => Err(match result {
                Ok(result) => TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    format!(
                        "The Android scrcpy process exited before {label} connected: {}.",
                        termination(&result)
                    ),
                )
                .retryable(true),
                Err(error) => error,
            }
            .into()),
        };
        STREAM.debug("scrcpy startup settled", &[("stage", LogValue::public(label))]);
        outcome
    }

    fn emit(&self, event: AndroidScreenStreamSourceEvent) {
        let callbacks = {
            let state = self.lock();
            if state.phase != Phase::Running {
                return;
            }
            state.callbacks.clone()
        };
        if let Some(callbacks) = callbacks {
            callbacks.emit(event);
        }
    }

    async fn fail(&self, error: TrailError) {
        let (callbacks, cancel, visual) = {
            let mut state = self.lock();
            if state.phase != Phase::Running {
                return;
            }
            state.phase = Phase::Stopped;
            (state.callbacks.take(), state.cancel.take(), state.visual_sample_task.take())
        };
        if let Some(cancel) = cancel {
            // The producer task may be the one failing: it has left its cancellable part.
            let _ = cancel.send(());
        }
        if let Some(visual) = visual {
            visual.abort();
        }
        self.resources.shutdown().await;
        if let Some(callbacks) = callbacks {
            callbacks.finish(error);
        }
    }

    fn request_visual_sample(&self) {
        let Some(sampler) = self.dependencies.visual_sampler.clone() else {
            let Some(inner) = self.weak.upgrade() else { return };
            tokio::spawn(async move {
                inner
                    .fail(TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "The Android stream has no decoded visual sampler.",
                    ))
                    .await;
            });
            return;
        };
        let geometry = {
            let mut state = self.lock();
            if state.phase != Phase::Running {
                return;
            }
            match (state.visual_sample_in_flight, state.capture_geometry, state.video_geometry) {
                (false, Some(capture), Some(emitted)) => {
                    state.visual_sample_in_flight = true;
                    state.visual_sample_pending = false;
                    VisualGeometry { capture, emitted }
                }
                _ => {
                    state.visual_sample_pending = true;
                    return;
                }
            }
        };
        self.start_visual_sample(sampler, geometry);
    }

    /// Samples until no request is left waiting.
    fn start_visual_sample(&self, sampler: AndroidScrcpyVisualSampler, mut geometry: VisualGeometry) {
        let Some(inner) = self.weak.upgrade() else { return };
        let mut state = self.lock();
        if state.phase != Phase::Running || !state.visual_sample_in_flight {
            return;
        }
        state.visual_sample_generation = state.visual_sample_generation.wrapping_add(1);
        let generation = state.visual_sample_generation;
        state.visual_sample_task = Some(tokio::spawn(async move {
            loop {
                match sampler(geometry.capture).await {
                    Ok(sample) => {
                        inner.emit(AndroidScreenStreamSourceEvent::Visual(AndroidScreenStreamVisualFrame {
                            captured_at_monotonic_nanoseconds: sample.captured_at_monotonic_nanoseconds,
                            geometry: geometry.emitted,
                            luma: sample.luma,
                        }));
                        match inner.complete_visual_sample(generation, true) {
                            Some(next) => geometry = next,
                            None => return,
                        }
                    }
                    Err(error) => {
                        inner.complete_visual_sample(generation, false);
                        // `fail` aborts this task, so it runs in one of its own.
                        let failing = inner.clone();
                        tokio::spawn(async move {
                            let error =
                                AndroidScrcpySourceError::from(error).into_trail_error("The Android visual sampler failed.");
                            failing.fail(error).await;
                        });
                        return;
                    }
                }
            }
        }));
    }

    fn complete_visual_sample(&self, generation: u64, allow_pending: bool) -> Option<VisualGeometry> {
        let mut state = self.lock();
        if state.visual_sample_generation != generation {
            return None;
        }
        if allow_pending
            && state.phase == Phase::Running
            && state.visual_sample_pending
            && let (Some(capture), Some(emitted)) = (state.capture_geometry, state.video_geometry)
        {
            state.visual_sample_pending = false;
            return Some(VisualGeometry { capture, emitted });
        }
        if !allow_pending {
            state.visual_sample_pending = false;
        }
        state.visual_sample_in_flight = false;
        None
    }

    /// The geometry the encoded size is derived from. The one the stream opened with goes stale when
    /// a foldable folds (other panel, size, density, display), so a live resolver is asked again for
    /// every session packet; one that reads the guest mid-switch contradicts the packet and is read
    /// once more. When it cannot agree, the opened geometry stands (logged): the mirror keeps
    /// going instead of ending on a transient read.
    async fn current_declared_geometry(
        &self,
        opened_with: ScreenGeometry,
        session: AndroidScrcpySessionGeometry,
    ) -> ScreenGeometry {
        let Some(live_geometry) = &self.dependencies.live_geometry else { return opened_with };
        for attempt in 0..2 {
            match live_geometry().await {
                Ok(live) => {
                    if AndroidStreamGeometry::same_shape(&live, session.pixel_width, session.pixel_height) {
                        self.lock().declared_geometry = Some(live);
                        return live;
                    }
                    let size = live
                        .pixel_size
                        .map_or_else(|| "none".to_owned(), |size| format!("{}x{}", size.width, size.height));
                    STREAM.debug(
                        "scrcpy live geometry disagrees with session",
                        &[
                            ("attempt", LogValue::public(attempt)),
                            ("live", LogValue::private(size)),
                            ("sessionWidth", LogValue::public(session.pixel_width)),
                            ("sessionHeight", LogValue::public(session.pixel_height)),
                        ],
                    );
                }
                Err(error) => STREAM.debug(
                    "scrcpy live geometry unresolved",
                    &[("attempt", LogValue::public(attempt)), ("cause", LogValue::private(error))],
                ),
            }
        }
        opened_with
    }
}

type ProcessExit = Shared<BoxFuture<'static, TrailResult<CommandResult>>>;

fn termination(result: &CommandResult) -> String {
    match result.termination {
        trail_android::command::CommandTermination::Exited(code) => format!("exited({code})"),
        trail_android::command::CommandTermination::Signaled(signal) => format!("signaled({signal})"),
    }
}

/// The screen as the device would capture it now: the declared geometry turned when the video says
/// the screen turned since it was declared.
fn capture_geometry(
    session: AndroidScrcpySessionGeometry,
    declared: ScreenGeometry,
) -> TrailResult<ScreenGeometry> {
    if session.orientation == ScreenOrientation::Unknown
        || declared.orientation == ScreenOrientation::Unknown
        || session.orientation == declared.orientation
    {
        return Ok(declared);
    }
    let viewport = declared.viewport_in_screen_points;
    let pixel_size = declared
        .pixel_size
        .map(|pixels| ScreenPixelSize::new(pixels.height, pixels.width))
        .transpose()?;
    ScreenGeometry::new(
        ScreenRect::new(viewport.x, viewport.y, viewport.height, viewport.width)?,
        pixel_size,
        declared.scale,
        declared.device_physical_orientation,
        None,
        declared.corner_radii,
    )
}

fn protocol_mismatch(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

fn startup_timeout(label: &'static str) -> TrailError {
    TrailError::new(
        TrailErrorCode::Timeout,
        format!("The Android scrcpy startup deadline expired while waiting for {label}."),
    )
    .retryable(true)
    .detail("operation", "android-scrcpy-startup")
    .detail("stage", label)
}

fn pending_startup_report(base: SessionTeardownReport) -> SessionTeardownReport {
    let mut failures = base.failures;
    failures.push(CleanupFailure::new(
        "android-scrcpy-startup-operation",
        TrailErrorCode::HostTransportUnavailable,
        "A cancelled scrcpy startup operation has not completed cleanup.",
    ));
    SessionTeardownReport::new(false, failures)
}
