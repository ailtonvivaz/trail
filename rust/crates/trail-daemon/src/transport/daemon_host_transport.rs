//! The daemon's loopback listener: how it is started, what it reports and how it stops.

use std::sync::Arc;

use futures_util::future::BoxFuture;
use tokio::sync::{mpsc, watch};
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_daemon_operations::{OperationRequest, OperationResult, OperationTable};
use trail_logging::Logger;

use super::{ForeignChannels, run_available_host_transport};
use crate::infrastructure::DaemonBearerToken;
use crate::observations::DaemonObservationChannelContext;

/// The answer for an operation of the contract nothing in this daemon serves yet.
pub fn not_served_error(operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This daemon does not serve this operation.")
        .detail("reason", "not_ported")
        .detail("operation", operation)
}

/// Finds what serves an operation of the contract.
pub trait DaemonOperations: Send + Sync {
    /// The work of `operation_id` for `request`; `None` when this daemon does not serve it.
    fn serve(&self, operation_id: &str, request: OperationRequest) -> Option<BoxFuture<'static, OperationResult>>;

    /// Where the channels of devices another process drives open, when there is one.
    fn foreign_channels(&self) -> Option<Arc<dyn ForeignChannels>> {
        None
    }
}

impl DaemonOperations for OperationTable {
    fn serve(&self, operation_id: &str, request: OperationRequest) -> Option<BoxFuture<'static, OperationResult>> {
        OperationTable::serve(self, operation_id, request)
    }
}

/// A process signal asking the daemon to stop.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonTerminationRequest {
    pub signal: String,
}

/// Why the listener could not start or keep serving.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonTransportFailure {
    Trail(TrailError),
    Cancelled,
    Other { type_name: &'static str, description: String },
}

impl DaemonTransportFailure {
    pub fn other(type_name: &'static str, error: &dyn std::fmt::Display) -> Self {
        Self::Other { type_name, description: error.to_string() }
    }

    pub fn type_name(&self) -> &'static str {
        match self {
            Self::Trail(_) => "TrailError",
            Self::Cancelled => "CancellationError",
            Self::Other { type_name, .. } => type_name,
        }
    }

    pub fn description(&self) -> String {
        match self {
            Self::Trail(error) => error.to_string(),
            Self::Cancelled => "cancelled".to_owned(),
            Self::Other { description, .. } => description.clone(),
        }
    }

    /// What the daemon tells its callers about the failure.
    pub fn public_error(&self) -> TrailError {
        match self {
            Self::Trail(error) => error.clone(),
            Self::Cancelled => TrailError::new(TrailErrorCode::Cancelled, "The daemon host transport was cancelled."),
            Self::Other { .. } => TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The daemon host transport stopped unexpectedly.",
            )
            .retryable(true)
            .cause(TrailErrorCode::Internal),
        }
    }
}

impl From<TrailError> for DaemonTransportFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

/// Runs once the listener is bound, with its port; a failure stops the daemon.
pub type DaemonListeningHandler = Box<dyn FnOnce(u16) -> BoxFuture<'static, Result<(), DaemonTransportFailure>> + Send>;

/// Runs once, after the listener stopped and the daemon drained.
pub type DaemonShutdownRequestedHandler = Box<dyn FnOnce() -> BoxFuture<'static, ()> + Send>;

/// What the listener serves and how it reports.
pub struct DaemonHostTransportOptions {
    pub application: Arc<DaemonApplication>,
    /// The REST operations. The listener handles `shutdownDaemon` and `retireDaemon` itself.
    pub operations: Arc<dyn DaemonOperations>,
    /// What each `/v0/observations` connection serves.
    pub observation_channel: DaemonObservationChannelContext,
    pub token: DaemonBearerToken,
    pub port: i64,
    pub maximum_web_socket_message_bytes: i64,
    pub logger: Logger,
    pub clock: SharedClock,
    pub termination_requests: Option<mpsc::UnboundedReceiver<DaemonTerminationRequest>>,
    pub on_listening: DaemonListeningHandler,
    pub on_shutdown_requested: DaemonShutdownRequestedHandler,
}

pub struct DaemonHostTransport;

impl DaemonHostTransport {
    pub const DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES: i64 = 1_048_576;

    /// Serves REST and WebSocket on `127.0.0.1:<port>` until the daemon shuts down.
    pub async fn run(options: DaemonHostTransportOptions) -> TrailResult<()> {
        if !(0..=65_535).contains(&options.port) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The daemon listener port is invalid.")
                .detail("field", "port"));
        }
        if options.maximum_web_socket_message_bytes <= 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The WebSocket message limit must be positive.",
            )
            .detail("field", "maximumWebSocketMessageBytes"));
        }
        if !trail_host::daemon_transport_available() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Trail daemon does not run on this operating system.",
            ));
        }
        run_available_host_transport(options).await
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OpenGateState {
    Waiting,
    Opened,
    Terminated,
}

/// Lets a WebSocket wait until the handler that owns it says the stream opened, or never will.
pub struct DaemonObservationTransportOpenGate {
    state: watch::Sender<OpenGateState>,
}

impl Default for DaemonObservationTransportOpenGate {
    fn default() -> Self {
        Self::new()
    }
}

impl DaemonObservationTransportOpenGate {
    pub fn new() -> Self {
        Self { state: watch::channel(OpenGateState::Waiting).0 }
    }

    /// `true` once opened, `false` once terminated.
    pub async fn wait_until_opened(&self) -> bool {
        let mut state = self.state.subscribe();
        match state.wait_for(|state| *state != OpenGateState::Waiting).await {
            Ok(state) => *state == OpenGateState::Opened,
            // The sender lives as long as the gate this call borrows.
            Err(_) => false,
        }
    }

    pub fn open(&self) {
        self.state.send_if_modified(|state| {
            if *state != OpenGateState::Waiting {
                return false;
            }
            *state = OpenGateState::Opened;
            true
        });
    }

    pub fn terminate(&self) {
        self.state.send_if_modified(|state| {
            if *state == OpenGateState::Terminated {
                return false;
            }
            *state = OpenGateState::Terminated;
            true
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;

    #[tokio::test]
    async fn the_event_pump_waits_until_the_opened_response_has_been_written() {
        let gate = Arc::new(DaemonObservationTransportOpenGate::new());
        let waiting = gate.clone();
        let waiter = tokio::spawn(async move { waiting.wait_until_opened().await });
        tokio::task::yield_now().await;
        gate.open();
        assert!(waiter.await.unwrap());
    }

    #[tokio::test]
    async fn a_transport_ending_before_open_releases_the_event_pump() {
        let gate = Arc::new(DaemonObservationTransportOpenGate::new());
        let waiting = gate.clone();
        let waiter = tokio::spawn(async move { waiting.wait_until_opened().await });
        tokio::task::yield_now().await;
        gate.terminate();
        assert!(!waiter.await.unwrap());
    }

    #[tokio::test]
    async fn opening_and_termination_are_idempotent() {
        let opened = DaemonObservationTransportOpenGate::new();
        opened.open();
        opened.open();
        assert!(opened.wait_until_opened().await);
        let terminated = DaemonObservationTransportOpenGate::new();
        terminated.terminate();
        terminated.terminate();
        assert!(!terminated.wait_until_opened().await);
    }

    #[test]
    fn a_failure_tells_its_callers_only_what_they_may_know() {
        let other = DaemonTransportFailure::other("IOError", &"address in use");
        let public = other.public_error();
        assert_eq!(public.code, TrailErrorCode::HostTransportUnavailable);
        assert_eq!(public.message, "The daemon host transport stopped unexpectedly.");
        assert!(public.retryable);
        assert_eq!(public.causes, vec![TrailErrorCode::Internal]);
        assert_eq!(
            DaemonTransportFailure::Cancelled.public_error().message,
            "The daemon host transport was cancelled."
        );
    }
}
