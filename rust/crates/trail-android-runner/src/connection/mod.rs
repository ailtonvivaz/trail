//! The authenticated, persistent endpoint of exactly one Android Runner generation.
//!
//! The connection owns graceful protocol shutdown plus the transport's socket and ADB forward
//! teardown. Instrumentation process ownership remains with the Session adapter.

mod exchange;
mod input;
mod tools;

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::AndroidRunnerMicrophone;
use trail_base::{
    Capabilities, CapabilityRequest, ContinuousRuntimeClock, EventStream, SharedClock, TrailError, TrailErrorCode,
    TrailResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, InputConnection, PerceptionRequest, PlatformPerceptionObservation,
    ScreenGeometry, SessionSetupFailure, SessionTeardownReport,
};
use uuid::Uuid;

use crate::error::{AndroidRunnerError, RunnerResult};
use crate::journal_timebase::AndroidRunnerJournalTimebase;
use crate::memoized_task::MemoizedTeardown;
use crate::protocol::{
    AndroidRunnerAccessibilityToolsConnection, AndroidRunnerClipboardToolsConnection,
    AndroidRunnerClipboardToolsSupport, AndroidRunnerFusedMockLocationConnection, AndroidRunnerHandshakeExpectation,
    AndroidRunnerMicrophoneConnection, AndroidRunnerPrivateProtocol as Protocol, AndroidRunnerPush,
    AndroidRunnerRegionalSupported, AndroidRunnerRegionalToolsConnection, AndroidRunnerScreenReaderConnection,
};
use crate::request_gate::{AndroidRunnerRequestGate, AndroidRunnerRequestGateError};
use crate::timeout::with_android_runner_timeout;
use crate::transport::{AndroidRunnerTransport, AndroidRunnerTransportError};

pub(crate) static LOG: Logger = Logger::new(Area::Android, "runner");

/// A Runner that has not answered a read after this long is stuck, not slow: the channel is closed
/// and the generation replaced. Reads during React Native screen transitions take up to ~8 s on a
/// production app; normal ones take well under one.
pub const DEFAULT_LATE_RESPONSE_DRAIN: Duration = Duration::from_secs(30);

/// A Runner connection that can prove its own absence after the Runner process is gone.
#[async_trait]
pub trait AndroidRunnerRecoverableConnection: DeviceSessionConnection {
    async fn recover_absence(&self) -> SessionTeardownReport;
}

/// What the authenticated Runner reads. Screenshot deliberately does not belong here: its bytes come
/// straight from the host-side ADB capture path, while geometry and perception stay fenced to the
/// warm Runner.
#[async_trait]
pub trait AndroidRunnerOutputConnection: AndroidRunnerRecoverableConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry>;
    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation>;
}

/// The complete warm Runner surface published by the Android Session adapter.
///
/// Output and input deliberately share the same authenticated transport and request gate. A mutation
/// must never escape through a parallel ADB command path or a second Runner channel.
pub trait AndroidRunnerSessionCapabilityConnection: AndroidRunnerOutputConnection + InputConnection {}

/// A Runner channel with unsolicited pushes (`AndroidRunnerPush`).
#[async_trait]
pub trait AndroidRunnerPushConnection: Send + Sync {
    /// A signal each time the Runner sends `push`; the first call subscribes this generation. The
    /// stream ends with the channel.
    async fn pushes(&self, push: AndroidRunnerPush) -> TrailResult<EventStream<()>>;
}

/// How long the connection waits, and how many requests may queue.
#[derive(Clone)]
pub struct AndroidRunnerConnectionOptions {
    pub response_timeout: Duration,
    /// How long a read the caller abandoned may keep the channel while the Runner finishes it.
    pub late_response_drain: Duration,
    /// Every deadline the connection enforces (handshake, exchange, action, drain).
    pub clock: SharedClock,
    pub maximum_queued_requests: usize,
}

impl Default for AndroidRunnerConnectionOptions {
    fn default() -> Self {
        Self {
            response_timeout: Duration::from_secs(5),
            late_response_drain: DEFAULT_LATE_RESPONSE_DRAIN,
            clock: ContinuousRuntimeClock::shared(),
            maximum_queued_requests: 32,
        }
    }
}

#[derive(Default)]
pub(crate) struct State {
    journal_timebase: AndroidRunnerJournalTimebase,
    mutation_outcome_uncertain: bool,
    /// Only the input holding the request gate can extend a queued exchange's wait.
    input_deadline: Option<u64>,
    cached_clipboard_tools_support: Option<AndroidRunnerClipboardToolsSupport>,
    cached_regional_tools_support: Option<bool>,
    /// The lists do not change while the device is up, so one read per connection serves them all.
    cached_regional_supported: Option<AndroidRunnerRegionalSupported>,
    shutdown: Option<MemoizedTeardown>,
    subscribed_pushes: HashSet<AndroidRunnerPush>,
}

pub(crate) struct Inner {
    pub(crate) transport: AndroidRunnerTransport,
    pub(crate) runner_instance_id: String,
    pub(crate) response_timeout: Duration,
    pub(crate) late_response_drain: Duration,
    pub(crate) clock: SharedClock,
    pub(crate) gate: AndroidRunnerRequestGate,
    state: Mutex<State>,
}

impl Inner {
    pub(crate) fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

pub struct AndroidRunnerConnection {
    pub(crate) inner: Arc<Inner>,
}

pub(crate) fn request_id() -> String {
    Uuid::new_v4().to_string()
}

impl AndroidRunnerConnection {
    /// Consumes the Runner-first handshake and proves readiness with an authenticated ping.
    pub async fn open(
        transport: AndroidRunnerTransport,
        expectation: &AndroidRunnerHandshakeExpectation,
        secret: &[u8],
        options: AndroidRunnerConnectionOptions,
    ) -> Result<Self, SessionSetupFailure> {
        match Self::authenticate(&transport, expectation, secret, &options).await {
            Ok(runner_instance_id) => {
                let connection = Self {
                    inner: Arc::new(Inner {
                        transport,
                        runner_instance_id,
                        response_timeout: options.response_timeout,
                        late_response_drain: options.late_response_drain,
                        clock: options.clock,
                        gate: AndroidRunnerRequestGate::new(options.maximum_queued_requests),
                        state: Mutex::default(),
                    }),
                };
                // Authentication alone is not readiness. The same fenced instance must answer.
                match connection.ping().await {
                    Ok(()) => Ok(connection),
                    Err(error) => {
                        let report = connection.inner.transport.close().await;
                        Err(SessionSetupFailure { error, resource_absence_proven: report.resource_absence_proven })
                    }
                }
            }
            Err(error) => {
                let report = transport.close().await;
                Err(SessionSetupFailure {
                    error: error.trail_error(),
                    resource_absence_proven: report.resource_absence_proven,
                })
            }
        }
    }

    async fn authenticate(
        transport: &AndroidRunnerTransport,
        expectation: &AndroidRunnerHandshakeExpectation,
        secret: &[u8],
        options: &AndroidRunnerConnectionOptions,
    ) -> RunnerResult<String> {
        let invalid = |message| AndroidRunnerError::from(TrailError::new(TrailErrorCode::InvalidArgument, message));
        if options.response_timeout.is_zero() {
            return Err(invalid("The Android Runner response timeout must be positive."));
        }
        if options.maximum_queued_requests == 0 {
            return Err(invalid("The Android Runner request queue limit must be positive."));
        }
        let clock = options.clock.as_ref();
        let body = with_android_runner_timeout(
            options.response_timeout,
            "android-runner-handshake",
            clock,
            transport.receive_body(Protocol::MAXIMUM_CONTROL_FRAME_SIZE),
        )
        .await?;
        let handshake = Protocol::validate_handshake(&body, expectation, secret)?;
        let accepted = Protocol::accepted_body(&handshake, expectation, secret)?;
        with_android_runner_timeout(
            options.response_timeout,
            "android-runner-handshake-accepted",
            clock,
            transport.send_body(&accepted, Protocol::MAXIMUM_CONTROL_FRAME_SIZE),
        )
        .await?;
        Ok(handshake.runner_instance_id)
    }

    fn require_open(&self) -> TrailResult<()> {
        let state = self.inner.state();
        if state.shutdown.is_some() || state.mutation_outcome_uncertain {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Runner session is unavailable or shutting down.",
            ));
        }
        Ok(())
    }

    fn graceful_shutdown(&self) -> impl Future<Output = SessionTeardownReport> + Send + use<> {
        let mut state = self.inner.state();
        let inner = self.inner.clone();
        let graceful = !state.mutation_outcome_uncertain;
        state.shutdown.get_or_insert_with(|| MemoizedTeardown::start(shut_down(inner, graceful))).report()
    }
}

async fn shut_down(inner: Arc<Inner>, graceful: bool) -> SessionTeardownReport {
    let mut failures = Vec::new();
    if graceful {
        let asked = with_android_runner_timeout(
            inner.response_timeout,
            "android-runner-graceful-shutdown",
            inner.clock.as_ref(),
            async {
                let _permit = inner.gate.acquire().await?;
                let request_id = request_id();
                let body = Protocol::shutdown_body(&request_id)?;
                inner.transport.send_body(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
                let response = inner.transport.receive_body(Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
                Protocol::validate_closing(&response, &request_id, &inner.runner_instance_id)
            },
        )
        .await;
        if let Err(error) = asked {
            if runner_already_gone(&error) {
                // Nobody is left to ask: the transport close below frees the host side and proves
                // it, which is what a device stop needs.
                LOG.debug(
                    "Android Runner already gone before its graceful shutdown",
                    &[("error", LogValue::private(&error))],
                );
            } else {
                let error = error.trail_error();
                failures.push(CleanupFailure::new("android-runner-private-channel", error.code, error.message));
            }
        }
    }
    let transport = inner.transport.close().await;
    failures.extend(transport.failures);
    SessionTeardownReport::new(transport.resource_absence_proven, failures)
}

/// The Runner cannot be asked to shut down because its channel is already closed or fenced (the
/// process was killed, or an earlier exchange lost the channel). A slow or refusing Runner is not
/// this case: it still reports its failure.
fn runner_already_gone(error: &AndroidRunnerError) -> bool {
    matches!(
        error,
        AndroidRunnerError::Transport(
            AndroidRunnerTransportError::ConnectionClosed | AndroidRunnerTransportError::ConnectionFailed
        ) | AndroidRunnerError::Gate(AndroidRunnerRequestGateError::Invalidated)
    )
}

impl Capabilities for AndroidRunnerConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn AndroidRunnerRecoverableConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerOutputConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerSessionCapabilityConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerPushConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerAccessibilityToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerRegionalToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerScreenReaderConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerFusedMockLocationConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerMicrophoneConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerMicrophone>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for AndroidRunnerConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.require_open()?;
        self.perform_exchange("android-runner-ping", false, |inner, request_id| async move {
            let body = Protocol::ping_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::validate_pong(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.graceful_shutdown().await
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for AndroidRunnerConnection {
    async fn recover_absence(&self) -> SessionTeardownReport {
        self.inner.transport.recover_absence().await
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for AndroidRunnerConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.require_open()?;
        self.perform_exchange("android-runner-screen", true, |inner, request_id| async move {
            let body = Protocol::screen_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::screen_geometry(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.require_open()?;
        self.perform_exchange("android-runner-perception", true, |inner, request_id| async move {
            let body = Protocol::perception_body(&request_id, &request.application_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            Protocol::perception_observation(&response, &request, &request_id, &inner.runner_instance_id)
        })
        .await
    }
}

impl AndroidRunnerSessionCapabilityConnection for AndroidRunnerConnection {}

#[async_trait]
impl AndroidRunnerPushConnection for AndroidRunnerConnection {
    /// A Runner that does not know the subscribe (or has no source for it, such as a device without
    /// a hinge sensor) fails it: the caller keeps its safety read.
    async fn pushes(&self, push: AndroidRunnerPush) -> TrailResult<EventStream<()>> {
        self.require_open()?;
        // Listening first: a push right after the subscription is not lost.
        let changes = self.inner.transport.pushes(push);
        let subscribed = self.inner.state().subscribed_pushes.contains(&push);
        if !subscribed {
            let operation = format!("android-runner-{}-subscribe", push.as_str());
            self.perform_exchange(&operation, false, move |inner, request_id| async move {
                let body = Protocol::subscribe_body(push, &request_id)?;
                let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
                Protocol::validate_subscribed(push, &response, &request_id, &inner.runner_instance_id)
            })
            .await?;
            self.inner.state().subscribed_pushes.insert(push);
        }
        Ok(changes)
    }
}

#[cfg(test)]
mod tests;
