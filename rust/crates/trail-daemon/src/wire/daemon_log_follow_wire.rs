//! What a log follow connection (`/v0/log-follows`) sends, and the protocol itself apart from the
//! socket that carries it: one native log producer per connection.

use std::sync::{Arc, Mutex, MutexGuard, Weak};

use serde::Deserialize;
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::sync::watch;
use trail_api::{self as api, ProtocolVersion};
use trail_base::{
    Buffering, EventStream, OwnedTask, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode,
    TrailResult, Yielded, throwing_event_stream,
};
use trail_daemon_application::DaemonApplication;
use trail_daemon_services::{LogFollowController, SessionHoldReleaseReason};
use trail_device::DeviceSelectionScope;
use trail_diagnostics::{LogFollowLimits, LogFollowProviderEvent, LogFollowRequest};
use trail_logging::{LogValue, Logger};
use trail_runtime::SessionOwnerRequest;

use super::inbound_json::decode_inbound;
use super::wire_json;
use crate::locking::locked;

/// One text message for the connection's writer; `terminal` ends the connection after it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonLogFollowWireResponse {
    pub text: String,
    pub terminal: bool,
}

/// What the connection's writer reads: the responses in order, then the end, or the error the
/// output ended with when even the last event could not be queued.
pub type DaemonLogFollowOutbound = ThrowingEventStream<DaemonLogFollowWireResponse, TrailError>;

/// What a log follow protocol needs to start.
pub struct DaemonLogFollowWireSessionOptions {
    pub application: Arc<DaemonApplication>,
    pub connection_id: String,
    pub selected_version: ProtocolVersion,
    /// `X-Trail-Client-Name` of the upgrade; the follow's owner carries it.
    pub client_name: Option<String>,
    pub maximum_message_bytes: usize,
    pub logger: Logger,
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OpenVersion {
    major: i64,
    minor: i64,
}

/// `logs.follow` as the daemon reads it: fields it does not know are left alone.
#[derive(Deserialize)]
struct OpenRequest {
    version: OpenVersion,
    r#type: String,
    #[serde(rename = "requestId")]
    request_id: String,
    #[serde(rename = "deviceId")]
    device_id: String,
    #[serde(rename = "clientKind")]
    client_kind: api::ClientKind,
    #[serde(rename = "clientInstanceId")]
    client_instance_id: String,
    scope: api::LogBackfillScope,
    #[serde(rename = "applicationId")]
    application_id: Option<String>,
    source: Option<api::LogSource>,
}

#[derive(Deserialize)]
struct CloseRequest {
    r#type: String,
    #[serde(rename = "requestId")]
    request_id: String,
}

#[derive(Serialize)]
struct OpenedEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    session: api::SessionSnapshot,
    scope: api::LogBackfillScope,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    application_id: Option<&'a str>,
}

#[derive(Serialize)]
struct EntryEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    entry: api::LogEntry,
}

#[derive(Serialize)]
struct DroppedEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    count: i64,
    reason: &'static str,
}

#[derive(Serialize)]
struct ClosedEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    reason: &'static str,
}

#[derive(Serialize)]
struct ErrorEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    error: api::TrailError,
}

/// Why the protocol gave up on the connection.
enum FollowError {
    Trail(TrailError),
    /// A message did not decode.
    Decoding,
    /// An event could not be encoded.
    Encoding,
    /// Nobody reads the output any more.
    Cancelled,
}

impl FollowError {
    fn type_name(&self) -> &'static str {
        match self {
            Self::Trail(_) => "TrailError",
            Self::Decoding => "DecodingError",
            Self::Encoding => "EncodingError",
            Self::Cancelled => "CancellationError",
        }
    }
}

impl From<TrailError> for FollowError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

#[derive(Clone)]
enum Phase {
    AwaitingOpen,
    Opening,
    Active(Arc<LogFollowController>),
    Closing,
    Terminal,
}

/// The producer of an active follow: a stop it obeys at its next wait, and the task itself, which
/// ends with the protocol at the latest.
struct Producer {
    stop: watch::Sender<bool>,
    _task: OwnedTask<()>,
}

struct FollowState {
    phase: Phase,
    sequence: i64,
    correlation_id: String,
    pending_open_termination: Option<SessionHoldReleaseReason>,
    producer: Option<Producer>,
}

impl FollowState {
    fn next_sequence(&mut self) -> i64 {
        self.sequence += 1;
        self.sequence
    }

    fn stop_producer(&self) {
        if let Some(producer) = &self.producer {
            producer.stop.send_replace(true);
        }
    }
}

/// What a message asks of the protocol, decided under the state's lock.
enum Admitted {
    Open,
    Close(Arc<LogFollowController>),
    Refused,
}

struct Protocol {
    application: Arc<DaemonApplication>,
    connection_id: String,
    selected_version: ProtocolVersion,
    client_name: Option<String>,
    maximum_message_bytes: usize,
    logger: Logger,
    output: ThrowingEventSender<DaemonLogFollowWireResponse, TrailError>,
    state: Mutex<FollowState>,
}

/// Transport-neutral, connection-scoped protocol for one native log producer.
pub struct DaemonLogFollowWireSession {
    protocol: Arc<Protocol>,
    outbound: Mutex<Option<DaemonLogFollowOutbound>>,
}

impl DaemonLogFollowWireSession {
    pub fn new(options: DaemonLogFollowWireSessionOptions) -> TrailResult<Self> {
        if options.connection_id.is_empty() || options.maximum_message_bytes == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Invalid log follow connection configuration.",
            ));
        }
        if options.selected_version != ProtocolVersion::CURRENT {
            return Err(TrailError::new(TrailErrorCode::ProtocolMismatch, "Log follow speaks another Trail protocol."));
        }
        let (output, outbound) = throwing_event_stream(Buffering::Oldest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
        Ok(Self {
            protocol: Arc::new(Protocol {
                application: options.application,
                connection_id: options.connection_id,
                selected_version: options.selected_version,
                client_name: options.client_name,
                maximum_message_bytes: options.maximum_message_bytes,
                logger: options.logger,
                output,
                state: Mutex::new(FollowState {
                    phase: Phase::AwaitingOpen,
                    sequence: 0,
                    correlation_id: "unknown".to_owned(),
                    pending_open_termination: None,
                    producer: None,
                }),
            }),
            outbound: Mutex::new(Some(outbound)),
        })
    }

    /// Everything the protocol sends, for the one writer: `None` after the first call.
    pub fn take_outbound(&self) -> Option<DaemonLogFollowOutbound> {
        locked(&self.outbound).take()
    }

    pub async fn receive_text(&self, text: &str) {
        self.protocol.receive_text(text).await;
    }

    pub async fn receive_binary(&self) {
        self.protocol.terminate(protocol_error("frame_type").into()).await;
    }

    /// The client went away.
    pub async fn disconnect(&self) {
        self.protocol.close_for_transport(SessionHoldReleaseReason::Disconnected).await;
    }

    /// The daemon ended the connection.
    pub async fn cancel(&self) {
        self.protocol.close_for_transport(SessionHoldReleaseReason::Cancelled).await;
    }
}

impl Protocol {
    fn state(&self) -> MutexGuard<'_, FollowState> {
        locked(&self.state)
    }

    async fn receive_text(self: &Arc<Self>, text: &str) {
        if text.len() > self.maximum_message_bytes {
            self.terminate(protocol_error("frame_size").into()).await;
            return;
        }
        if let Err(error) = self.answer(text).await {
            self.terminate(error).await;
        }
    }

    async fn answer(self: &Arc<Self>, text: &str) -> Result<(), FollowError> {
        let discriminator: Discriminator = decode(text)?;
        let admitted = {
            let mut state = self.state();
            match (&state.phase, discriminator.r#type.as_str()) {
                (Phase::AwaitingOpen, "logs.follow") => {
                    state.phase = Phase::Opening;
                    Admitted::Open
                }
                (Phase::Active(controller), "logs.close") => Admitted::Close(controller.clone()),
                _ => Admitted::Refused,
            }
        };
        match admitted {
            Admitted::Open => self.open(text).await,
            Admitted::Close(controller) => self.close(text, controller).await,
            Admitted::Refused => {
                self.terminate(protocol_error("message_phase_or_type").into()).await;
                Ok(())
            }
        }
    }

    async fn open(self: &Arc<Self>, text: &str) -> Result<(), FollowError> {
        let request: OpenRequest = decode(text)?;
        self.state().correlation_id.clone_from(&request.request_id);
        if request.r#type != "logs.follow"
            || request.request_id.is_empty()
            || request.device_id.is_empty()
            || request.client_instance_id.is_empty()
            || request.version.major != i64::from(self.selected_version.major)
            || request.version.minor != i64::from(self.selected_version.minor)
        {
            return Err(protocol_error("open").into());
        }
        let follow_request = LogFollowRequest::new(
            trail_wire::log_backfill_scope(request.scope),
            request.application_id.clone(),
            request.source.map(trail_wire::log_source),
        )?;
        let device_id =
            self.application.resolve_device_selector(&request.device_id, DeviceSelectionScope::Started).await?;
        let owner = SessionOwnerRequest::new(
            trail_wire::session_client_kind(request.client_kind, false)?,
            request.client_instance_id.as_str(),
            "logs.follow",
            request.request_id.as_str(),
            self.client_name.as_deref(),
        )?;
        let controller =
            self.application.open_log_follow(&self.connection_id, &device_id, follow_request, &owner).await?;

        let pending = {
            let mut state = self.state();
            match state.pending_open_termination {
                Some(reason) => {
                    state.phase = Phase::Closing;
                    Some(reason)
                }
                None => {
                    state.phase = Phase::Active(controller.clone());
                    let event = OpenedEvent {
                        version: self.selected_version,
                        sequence: state.next_sequence(),
                        r#type: "logs.opened",
                        correlation_id: &request.request_id,
                        session: trail_wire::session(&controller.snapshot),
                        scope: request.scope,
                        application_id: request.application_id.as_deref(),
                    };
                    self.emit(&event, false)?;
                    let (stop, stopped) = watch::channel(false);
                    let task = OwnedTask::spawn(produce(
                        Arc::downgrade(self),
                        controller.clone(),
                        controller.take_events(),
                        stopped,
                    ));
                    state.producer = Some(Producer { stop, _task: task });
                    None
                }
            }
        };
        if let Some(reason) = pending {
            controller.close(reason).await;
            self.state().phase = Phase::Terminal;
            self.output.finish();
        }
        Ok(())
    }

    async fn close(&self, text: &str, controller: Arc<LogFollowController>) -> Result<(), FollowError> {
        let request: CloseRequest = decode(text)?;
        if request.r#type != "logs.close" || request.request_id.is_empty() {
            return Err(protocol_error("close").into());
        }
        {
            let mut state = self.state();
            if !matches!(&state.phase, Phase::Active(current) if Arc::ptr_eq(current, &controller)) {
                return Err(protocol_error("close_phase").into());
            }
            state.phase = Phase::Closing;
            state.stop_producer();
        }
        controller.close(SessionHoldReleaseReason::ClientRequest).await;
        let mut state = self.state();
        self.emit_closed(&mut state, "client_request", true)?;
        state.phase = Phase::Terminal;
        self.output.finish();
        Ok(())
    }

    /// One event of the producer; false once the follow is no longer the producer's to feed.
    fn produce_event(&self, event: LogFollowProviderEvent) -> Result<bool, FollowError> {
        let mut state = self.state();
        if !matches!(state.phase, Phase::Active(_)) {
            return Ok(false);
        }
        let sequence = state.next_sequence();
        match event {
            LogFollowProviderEvent::Entry(entry) => self.emit(
                &EntryEvent {
                    version: self.selected_version,
                    sequence,
                    r#type: "logs.entry",
                    correlation_id: &state.correlation_id,
                    entry: trail_wire::log_entry(&entry),
                },
                false,
            )?,
            LogFollowProviderEvent::Dropped(drop) => self.emit(
                &DroppedEvent {
                    version: self.selected_version,
                    sequence,
                    r#type: "logs.dropped",
                    correlation_id: &state.correlation_id,
                    count: drop.count,
                    reason: drop.reason.as_str(),
                },
                false,
            )?,
        }
        Ok(true)
    }

    /// The source ended on its own: the follow closes and says so.
    async fn source_ended(&self, controller: &LogFollowController) -> Result<(), FollowError> {
        {
            let mut state = self.state();
            if !matches!(state.phase, Phase::Active(_)) {
                return Ok(());
            }
            state.phase = Phase::Closing;
        }
        controller.close(SessionHoldReleaseReason::Invalidated).await;
        let mut state = self.state();
        self.emit_closed(&mut state, "source_ended", true)?;
        state.phase = Phase::Terminal;
        self.output.finish();
        Ok(())
    }

    async fn terminate(&self, error: FollowError) {
        let controller = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::Active(controller) => {
                    state.phase = Phase::Closing;
                    state.stop_producer();
                    Some(controller)
                }
                Phase::Opening => {
                    state.pending_open_termination.get_or_insert(SessionHoldReleaseReason::Invalidated);
                    None
                }
                Phase::AwaitingOpen => {
                    state.phase = Phase::Closing;
                    None
                }
                Phase::Closing | Phase::Terminal => return,
            }
        };
        if let Some(controller) = controller {
            let reason = match error {
                FollowError::Cancelled => SessionHoldReleaseReason::Cancelled,
                _ => SessionHoldReleaseReason::Invalidated,
            };
            controller.close(reason).await;
        }
        let mut state = self.state();
        let normalized = normalize(&error);
        self.logger.debug(
            "Log follow terminated with a protocol or source error",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(&state.correlation_id)),
                ("error.code", LogValue::public(normalized.code)),
                ("error.type", LogValue::public(error.type_name())),
            ],
        );
        let sequence = state.next_sequence();
        let event = ErrorEvent {
            version: self.selected_version,
            sequence,
            r#type: "logs.error",
            correlation_id: &state.correlation_id,
            error: trail_wire::error_model(&normalized, &state.correlation_id),
        };
        let emitted = self.emit(&event, true);
        state.phase = Phase::Terminal;
        match emitted {
            Ok(()) => self.output.finish(),
            Err(failure) => self.output.fail(normalize(&failure)),
        }
    }

    async fn close_for_transport(&self, reason: SessionHoldReleaseReason) {
        let controller = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::Active(controller) => {
                    state.phase = Phase::Closing;
                    state.stop_producer();
                    controller
                }
                Phase::Opening => {
                    state.pending_open_termination.get_or_insert(reason);
                    return;
                }
                Phase::AwaitingOpen => {
                    state.phase = Phase::Terminal;
                    self.output.finish();
                    return;
                }
                Phase::Closing | Phase::Terminal => return,
            }
        };
        controller.close(reason).await;
        self.state().phase = Phase::Terminal;
        self.output.finish();
    }

    fn emit_closed(&self, state: &mut FollowState, reason: &'static str, terminal: bool) -> Result<(), FollowError> {
        let sequence = state.next_sequence();
        self.emit(
            &ClosedEvent {
                version: self.selected_version,
                sequence,
                r#type: "logs.closed",
                correlation_id: &state.correlation_id,
                reason,
            },
            terminal,
        )
    }

    fn emit<T: Serialize>(&self, event: &T, terminal: bool) -> Result<(), FollowError> {
        let text = wire_json(event).map_err(|_| FollowError::Encoding)?;
        match self.output.send(DaemonLogFollowWireResponse { text, terminal }) {
            Yielded::Enqueued => Ok(()),
            Yielded::Dropped(_) => Err(TrailError::new(
                TrailErrorCode::DaemonUnavailable,
                "The log follow client could not keep up with the daemon.",
            )
            .retryable(true)
            .into()),
            Yielded::Terminated(_) => Err(FollowError::Cancelled),
        }
    }
}

/// Feeds the follow's events to the protocol until the source ends, fails, or the protocol stops
/// it. A stop leaves the close and the last event to whoever stopped it.
async fn produce(
    protocol: Weak<Protocol>,
    controller: Arc<LogFollowController>,
    events: Option<EventStream<TrailResult<LogFollowProviderEvent>>>,
    mut stopped: watch::Receiver<bool>,
) {
    let Some(mut events) = events else {
        if let Some(protocol) = protocol.upgrade() {
            finish_source(&protocol, &controller).await;
        }
        return;
    };
    loop {
        let event = tokio::select! {
            biased;
            _ = stopped.wait_for(|stop| *stop) => return,
            event = events.next() => event,
        };
        let Some(protocol) = protocol.upgrade() else { return };
        match event {
            Some(Ok(event)) => match protocol.produce_event(event) {
                Ok(true) => {}
                Ok(false) | Err(FollowError::Cancelled) => return,
                Err(error) => {
                    protocol.terminate(error).await;
                    return;
                }
            },
            Some(Err(error)) => {
                protocol.terminate(FollowError::Trail(error)).await;
                return;
            }
            None => {
                finish_source(&protocol, &controller).await;
                return;
            }
        }
    }
}

async fn finish_source(protocol: &Protocol, controller: &LogFollowController) {
    match protocol.source_ended(controller).await {
        // Nobody reads the output: the transport closes the follow.
        Ok(()) | Err(FollowError::Cancelled) => {}
        Err(error) => protocol.terminate(error).await,
    }
}

fn decode<T: DeserializeOwned>(text: &str) -> Result<T, FollowError> {
    decode_inbound(text).map_err(|_| FollowError::Decoding)
}

fn protocol_error(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The log follow message did not match the Trail protocol.")
        .detail("field", field)
}

fn normalize(error: &FollowError) -> TrailError {
    match error {
        FollowError::Trail(error) => error.clone(),
        FollowError::Cancelled => TrailError::new(TrailErrorCode::Cancelled, "The log follow was cancelled."),
        FollowError::Decoding => protocol_error("message"),
        FollowError::Encoding => {
            TrailError::new(TrailErrorCode::Internal, "The daemon could not process the log follow.")
                .cause(TrailErrorCode::Internal)
        }
    }
}
