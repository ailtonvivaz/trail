//! Reaches a starting Runner: forward, connect, handshake, retried until the start deadline.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::SharedCommandRunner;
use trail_base::{SharedClock, TrailError, TrailErrorCode, monotonic_deadline};
use trail_session::RuntimePolicy;

use crate::connection::{
    AndroidRunnerConnection, AndroidRunnerConnectionOptions, AndroidRunnerSessionCapabilityConnection,
};
use crate::error::AndroidRunnerError;
use crate::forward::AndroidRunnerADBForwardController;
use crate::launch_error::AndroidRunnerLaunchError;
use crate::protocol::AndroidRunnerHandshakeExpectation;
use crate::socket::{AndroidRunnerSocketConnecting, TcpAndroidRunnerSocketConnector};
use crate::transport::{AndroidRunnerTransport, AndroidRunnerTransportOpenError};

pub struct AndroidRunnerSessionOpenRequest<'a> {
    pub adb_path: &'a Path,
    pub runner: SharedCommandRunner,
    pub serial: &'a str,
    pub guest_port: u16,
    pub expectation: &'a AndroidRunnerHandshakeExpectation,
    pub secret: &'a [u8],
    pub policy: RuntimePolicy,
}

#[async_trait]
pub trait AndroidRunnerSessionOpening: Send + Sync {
    async fn open(
        &self,
        request: AndroidRunnerSessionOpenRequest<'_>,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError>;
}

pub struct AndroidRunnerSessionOpener {
    clock: SharedClock,
    socket_connector: Arc<dyn AndroidRunnerSocketConnecting>,
}

impl AndroidRunnerSessionOpener {
    pub fn new(clock: SharedClock) -> Self {
        Self::with_connector(clock, Arc::new(TcpAndroidRunnerSocketConnector))
    }

    pub fn with_connector(clock: SharedClock, socket_connector: Arc<dyn AndroidRunnerSocketConnecting>) -> Self {
        Self { clock, socket_connector }
    }
}

const RETRY_INTERVAL: Duration = Duration::from_millis(50);

#[async_trait]
impl AndroidRunnerSessionOpening for AndroidRunnerSessionOpener {
    async fn open(
        &self,
        request: AndroidRunnerSessionOpenRequest<'_>,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        let clock = self.clock.as_ref();
        let policy = request.policy;
        let deadline =
            monotonic_deadline(Duration::from_nanos(policy.runner_start_deadline_nanoseconds), clock.now());
        let mut last_error: Option<TrailError> = None;

        while clock.now() < deadline {
            let remaining = deadline.saturating_sub(clock.now());
            let attempt_timeout = Duration::from_nanos(policy.connection_deadline_nanoseconds.min(remaining));
            let controller = Arc::new(AndroidRunnerADBForwardController::new(
                PathBuf::from(request.adb_path),
                Arc::new(request.runner.clone()),
            ));
            let transport = AndroidRunnerTransport::open(
                request.serial,
                request.guest_port,
                controller,
                self.socket_connector.clone(),
                attempt_timeout,
                clock,
            )
            .await;
            let failure = match transport {
                Ok(transport) => {
                    let options = AndroidRunnerConnectionOptions {
                        response_timeout: Duration::from_nanos(policy.ping_deadline_nanoseconds),
                        clock: self.clock.clone(),
                        ..AndroidRunnerConnectionOptions::default()
                    };
                    match AndroidRunnerConnection::open(transport, request.expectation, request.secret, options).await {
                        Ok(connection) => return Ok(Arc::new(connection)),
                        Err(failure) => failure,
                    }
                }
                Err(AndroidRunnerTransportOpenError::Setup(failure)) => failure,
                // Retried until the deadline: the outcome is logged by the caller, which gets the
                // last of these when the Runner never answers.
                Err(AndroidRunnerTransportOpenError::Refused(error)) => {
                    last_error = match error {
                        AndroidRunnerError::Trail(error) => Some(error),
                        AndroidRunnerError::Transport(error) => Some(error.trail_error()),
                        AndroidRunnerError::Protocol(_) | AndroidRunnerError::Gate(_) => None,
                    };
                    if !self.pause(deadline).await {
                        break;
                    }
                    continue;
                }
            };
            let transient = matches!(
                failure.error.code,
                TrailErrorCode::HostTransportUnavailable | TrailErrorCode::RunnerUnavailable | TrailErrorCode::Timeout
            );
            if !(failure.resource_absence_proven && transient) {
                // A connected Runner that rejects authentication or identity is definitive. A retry
                // would target the same incompatible generation and obscure the cause.
                return Err(AndroidRunnerLaunchError::Setup(failure));
            }
            last_error = Some(failure.error);
            if !self.pause(deadline).await {
                break;
            }
        }

        Err(AndroidRunnerLaunchError::Trail(last_error.unwrap_or_else(|| {
            TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Runner did not open its authenticated channel before the deadline.",
            )
            .retryable(true)
            .detail("serial", request.serial)
        })))
    }
}

impl AndroidRunnerSessionOpener {
    /// Waits before the next try; false once the deadline passed.
    async fn pause(&self, deadline: u64) -> bool {
        let now = self.clock.now();
        if now >= deadline {
            return false;
        }
        self.clock.sleep_until(monotonic_deadline(RETRY_INTERVAL, now).min(deadline)).await;
        true
    }
}
