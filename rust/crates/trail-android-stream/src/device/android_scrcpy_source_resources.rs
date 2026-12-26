//! Everything one scrcpy producer holds (tunnel, sockets, process), and the control channel.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use trail_android::log::STREAM;
use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{CleanupFailure, SessionTeardownReport};

use super::android_scrcpy_dependencies::AndroidScrcpyProcessLeasing;
use super::android_scrcpy_process::{AndroidScrcpyCleanupReport, AndroidScrcpyProcessError};
use super::android_scrcpy_protocol::AndroidScrcpyProtocol;
use super::android_scrcpy_source_error::AndroidScrcpySourceError;
use super::android_scrcpy_tunnel::{AndroidScrcpyStreamSocket, AndroidScrcpyTunnel};

/// Identifies a control connection, unique in the process.
static CHANNEL_COUNTER: AtomicU64 = AtomicU64::new(0);

type Teardown = Shared<BoxFuture<'static, SessionTeardownReport>>;
type Socket = Arc<dyn AndroidScrcpyStreamSocket>;
type Tunnel = Arc<dyn AndroidScrcpyTunnel>;
type Process = Arc<dyn AndroidScrcpyProcessLeasing>;

#[derive(Clone, Default)]
enum ControlSignal {
    #[default]
    Pending,
    Failed(TrailError),
    Stopped,
}

#[derive(Default)]
struct State {
    tunnel: Option<Tunnel>,
    video: Option<Socket>,
    control: Option<Socket>,
    control_channel: u64,
    process: Option<Process>,
    media_synchronized: bool,
    reset_video_pending: bool,
    reset_video_task: Option<JoinHandle<()>>,
    control_failure: Option<TrailError>,
    stopped: bool,
    setup_failures: Vec<CleanupFailure>,
    late_failures: Vec<CleanupFailure>,
    shutdown_task: Option<Teardown>,
    recovery_tunnel: Option<Tunnel>,
    recovery_video: Option<Socket>,
    recovery_control: Option<Socket>,
    recovery_process: Option<Process>,
    recovery_task: Option<Teardown>,
    proven_recovery: Option<SessionTeardownReport>,
}

struct Inner {
    state: Mutex<State>,
    signal: watch::Sender<ControlSignal>,
    clock: SharedClock,
    reset_video_timeout: Duration,
}

#[derive(Clone)]
pub struct AndroidScrcpySourceResources {
    inner: Arc<Inner>,
}

impl AndroidScrcpySourceResources {
    pub fn new(clock: SharedClock, reset_video_timeout: Duration) -> Self {
        let inner = Inner {
            state: Mutex::default(),
            signal: watch::Sender::new(ControlSignal::Pending),
            clock,
            reset_video_timeout: reset_video_timeout.max(Duration::from_nanos(1)),
        };
        Self { inner: Arc::new(inner) }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.inner.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn install_tunnel(&self, tunnel: Tunnel) {
        {
            let mut state = self.lock();
            state.recovery_tunnel = Some(tunnel.clone());
            if !state.stopped {
                state.tunnel = Some(tunnel);
                return;
            }
        }
        if !tunnel.close().await {
            self.lock().late_failures.push(close_failure("android-scrcpy-tunnel"));
        }
    }

    pub async fn install_video(&self, video: Socket) {
        {
            let mut state = self.lock();
            state.recovery_video = Some(video.clone());
            if !state.stopped {
                state.video = Some(video);
                return;
            }
        }
        if !video.close().await {
            self.lock().late_failures.push(close_failure("android-scrcpy-video-socket"));
        }
    }

    pub async fn install_control(&self, control: Socket) {
        {
            let mut state = self.lock();
            state.recovery_control = Some(control.clone());
            if !state.stopped {
                state.control = Some(control);
                state.control_channel = CHANNEL_COUNTER.fetch_add(1, Ordering::Relaxed) + 1;
                self.start_reset_video_if_needed(&mut state);
                return;
            }
        }
        if !control.close().await {
            self.lock().late_failures.push(close_failure("android-scrcpy-control-socket"));
        }
    }

    pub async fn install_process(&self, process: Process) {
        {
            let mut state = self.lock();
            state.recovery_process = Some(process.clone());
            if !state.stopped {
                state.process = Some(process);
                return;
            }
        }
        let report = process.stop().await;
        self.lock().late_failures.extend(failures(&report));
    }

    pub fn record_setup_failure(&self, error: &AndroidScrcpySourceError) {
        let AndroidScrcpySourceError::Process(AndroidScrcpyProcessError::StartRolledBack { cleanup_issues, .. }) =
            error
        else {
            return;
        };
        self.lock().setup_failures.extend(cleanup_issues.iter().map(|issue| {
            CleanupFailure::new(
                format!("android-scrcpy-{}", issue.operation),
                TrailErrorCode::HostTransportUnavailable,
                if issue.cause.is_empty() { "scrcpy startup rollback was not proven." } else { issue.cause.as_str() },
            )
        }));
    }

    /// The live control connection's identity; `None` while there is none.
    pub fn control_channel(&self) -> Option<u64> {
        let state = self.lock();
        let live = !state.stopped && state.control_failure.is_none() && state.control.is_some();
        live.then_some(state.control_channel)
    }

    /// Writes input messages in order. A write that fails or times out breaks the control channel
    /// the same way a failed RESET_VIDEO does: the producer terminates.
    pub async fn write_control(&self, messages: Vec<Bytes>) -> TrailResult<()> {
        let control = {
            let state = self.lock();
            match (&state.control, &state.control_failure) {
                (Some(control), None) if !state.stopped => control.clone(),
                (_, failure) => {
                    return Err(failure.clone().unwrap_or_else(|| {
                        TrailError::new(
                            TrailErrorCode::HostTransportUnavailable,
                            "The Android scrcpy control channel is closed.",
                        )
                        .retryable(true)
                        .detail("operation", "android-scrcpy-control")
                    }));
                }
            }
        };
        for message in messages {
            if let Err(error) = self.write_message(&message, "input", &control).await {
                self.record_control_failure(error.clone());
                return Err(error);
            }
        }
        Ok(())
    }

    fn record_control_failure(&self, failure: TrailError) {
        let mut state = self.lock();
        if state.stopped || state.control_failure.is_some() {
            return;
        }
        state.control_failure = Some(failure.clone());
        state.reset_video_pending = false;
        self.inner.signal.send_replace(ControlSignal::Failed(failure));
    }

    pub fn request_reset_video(&self, satisfied_by_initial_sync: bool) {
        let mut state = self.lock();
        if state.stopped || state.control_failure.is_some() {
            return;
        }
        if satisfied_by_initial_sync {
            if !state.media_synchronized {
                state.reset_video_pending = true;
            }
            return;
        }
        state.reset_video_pending = true;
        self.start_reset_video_if_needed(&mut state);
    }

    pub fn mark_media_synchronized(&self, satisfying_pending_request: bool) {
        let mut state = self.lock();
        if state.stopped {
            return;
        }
        state.media_synchronized = true;
        if satisfying_pending_request {
            // scrcpy's startup IDR already satisfies the subscriber that opened the source.
            state.reset_video_pending = false;
        }
        self.start_reset_video_if_needed(&mut state);
    }

    /// Waits for the control channel to break; `None` when the resources are shut down first.
    pub async fn next_control_failure(&self) -> Option<TrailError> {
        let mut signal = self.inner.signal.subscribe();
        let value = signal.wait_for(|value| !matches!(value, ControlSignal::Pending)).await;
        match value.as_deref() {
            Ok(ControlSignal::Failed(error)) => Some(error.clone()),
            _ => None,
        }
    }

    fn start_reset_video_if_needed(&self, state: &mut State) {
        if state.stopped
            || state.control_failure.is_some()
            || !state.media_synchronized
            || !state.reset_video_pending
            || state.reset_video_task.is_some()
        {
            return;
        }
        let Some(control) = state.control.clone() else { return };
        state.reset_video_pending = false;
        let resources = self.clone();
        state.reset_video_task = Some(tokio::spawn(async move {
            let result = resources
                .write_message(AndroidScrcpyProtocol::RESET_VIDEO_CONTROL_MESSAGE, "RESET_VIDEO", &control)
                .await;
            resources.complete_reset_video(result);
        }));
    }

    fn complete_reset_video(&self, result: TrailResult<()>) {
        {
            let mut state = self.lock();
            state.reset_video_task = None;
            if state.stopped {
                return;
            }
            if result.is_ok() {
                self.start_reset_video_if_needed(&mut state);
            }
        }
        if let Err(error) = result {
            self.record_control_failure(error);
        }
    }

    /// One whole message within the write timeout. A write that does not finish (deadline or a
    /// caller that stops waiting) closes the socket: a half-written message cannot be resumed.
    async fn write_message(&self, message: &[u8], label: &str, control: &Socket) -> TrailResult<()> {
        let abandoned = OnDrop::new({
            let control = control.clone();
            move || {
                let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
                runtime.spawn(async move {
                    if !control.close().await {
                        STREAM.debug("cancelled scrcpy write could not prove control socket closure", &[]);
                    }
                });
            }
        });
        let outcome = tokio::select! {
            biased;
            result = control.write(message) => Some(result),
            () = self.inner.clock.sleep_for(self.inner.reset_video_timeout) => None,
        };
        abandoned.disarm();
        match outcome {
            Some(Ok(())) => Ok(()),
            Some(Err(error)) => {
                STREAM.debug("scrcpy control write failed", &[("cause", LogValue::private(error))]);
                Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android scrcpy control socket rejected a control message.",
                )
                .retryable(true))
            }
            None => {
                if !control.close().await {
                    STREAM.debug(
                        "scrcpy write timeout could not prove control socket closure",
                        &[("label", LogValue::private(label))],
                    );
                }
                Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    format!("The Android scrcpy control socket timed out writing {label}."),
                )
                .retryable(true)
                .detail(
                    "operation",
                    if label == "RESET_VIDEO" { "android-scrcpy-reset-video" } else { "android-scrcpy-control" },
                ))
            }
        }
    }

    /// Closes everything once. It runs in its own task, so it finishes even when the caller stops
    /// waiting.
    pub async fn shutdown(&self) -> SessionTeardownReport {
        let task = {
            let mut state = self.lock();
            match &state.shutdown_task {
                Some(task) => task.clone(),
                None => {
                    state.stopped = true;
                    state.reset_video_pending = false;
                    let reset = state.reset_video_task.take();
                    if state.control_failure.is_none() {
                        self.inner.signal.send_replace(ControlSignal::Stopped);
                    }
                    let tunnel = state.tunnel.take();
                    let video = state.video.take();
                    let control = state.control.take();
                    let process = state.process.take();
                    let mut failed = state.setup_failures.clone();
                    let task = shared(tokio::spawn(async move {
                        if let Some(video) = video
                            && !video.close().await
                        {
                            failed.push(close_failure("android-scrcpy-video-socket"));
                        }
                        if let Some(control) = control
                            && !control.close().await
                        {
                            failed.push(close_failure("android-scrcpy-control-socket"));
                        }
                        if let Some(reset) = reset {
                            // The closed socket ends the write; either way it is over.
                            reset.abort();
                            let _ = reset.await;
                        }
                        if let Some(tunnel) = tunnel
                            && !tunnel.close().await
                        {
                            failed.push(close_failure("android-scrcpy-tunnel"));
                        }
                        if let Some(process) = process {
                            failed.extend(failures(&process.stop().await));
                        }
                        SessionTeardownReport::new(failed.is_empty(), failed)
                    }));
                    state.shutdown_task = Some(task.clone());
                    task
                }
            }
        };
        task.await
    }

    pub async fn final_report(&self) -> SessionTeardownReport {
        let base = self.shutdown().await;
        let late = self.lock().late_failures.clone();
        let proven = base.resource_absence_proven && late.is_empty();
        SessionTeardownReport::new(proven, base.failures.into_iter().chain(late).collect())
    }

    pub async fn recover_absence(&self, guest_serial: Option<String>) -> SessionTeardownReport {
        let task = {
            let mut state = self.lock();
            if let Some(proven) = &state.proven_recovery {
                return proven.clone();
            }
            match &state.recovery_task {
                Some(task) => task.clone(),
                None => {
                    let tunnel = state.recovery_tunnel.clone();
                    let video = state.recovery_video.clone();
                    let control = state.recovery_control.clone();
                    let process = state.recovery_process.clone();
                    let task = shared(tokio::spawn(async move {
                        let mut failed = Vec::new();
                        if let Some(video) = video
                            && !video.close().await
                        {
                            failed.push(close_failure("android-scrcpy-video-socket"));
                        }
                        if let Some(control) = control
                            && !control.close().await
                        {
                            failed.push(close_failure("android-scrcpy-control-socket"));
                        }
                        if let Some(tunnel) = tunnel
                            && !tunnel.close().await
                        {
                            failed.push(close_failure("android-scrcpy-tunnel"));
                        }
                        if let Some(process) = process {
                            failed.extend(failures(&process.recover_absence(guest_serial).await));
                        }
                        SessionTeardownReport::new(failed.is_empty(), failed)
                    }));
                    state.recovery_task = Some(task.clone());
                    task
                }
            }
        };
        let report = task.await;
        let mut state = self.lock();
        state.recovery_task = None;
        if report.resource_absence_proven {
            state.proven_recovery = Some(report.clone());
        }
        report
    }
}

fn shared(task: JoinHandle<SessionTeardownReport>) -> Teardown {
    task.map(|result| {
        result.unwrap_or_else(|error| {
            STREAM.debug("scrcpy teardown task failed", &[("cause", LogValue::private(error))]);
            SessionTeardownReport::new(false, Vec::new())
        })
    })
    .boxed()
    .shared()
}

fn failures(report: &AndroidScrcpyCleanupReport) -> Vec<CleanupFailure> {
    let mut failed = Vec::new();
    if !report.process_terminated {
        failed.push(close_failure("android-scrcpy-process"));
    }
    if !report.guest_process_absent {
        failed.push(close_failure("android-scrcpy-guest-process"));
    }
    if !report.remote_artifact_absent {
        failed.push(close_failure("android-scrcpy-remote-artifact"));
    }
    failed.extend(report.issues.iter().map(|issue| {
        CleanupFailure::new(
            format!("android-scrcpy-{}", issue.operation),
            TrailErrorCode::HostTransportUnavailable,
            if issue.cause.is_empty() { "scrcpy cleanup was not proven." } else { issue.cause.as_str() },
        )
    }));
    failed
}

fn close_failure(resource: &str) -> CleanupFailure {
    CleanupFailure::new(
        resource,
        TrailErrorCode::HostTransportUnavailable,
        "The scrcpy resource could not be proven absent.",
    )
}
