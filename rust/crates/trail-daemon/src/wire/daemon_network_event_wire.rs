//! What a network event stream connection (`/v0/network-events`) sends, which protocol it speaks,
//! and the protocol itself apart from the socket that carries it: one traffic's live events.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Serialize};
use tokio::sync::Notify;
use trail_api::{ClientKind, ProtocolVersion};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_daemon_services::{NetworkEventStreamController, NetworkEventStreamOpened, NetworkEventStreamRelease};
use trail_device::DeviceSelectionScope;
use trail_logging::{LogValue, Logger};
use trail_network::{NetworkEvent, NetworkEventDelivery, NetworkEventStreamCloseReason};
use trail_runtime::SessionOwnerRequest;

use super::inbound_json::decode_inbound;
use super::wire_json;
use crate::locking::locked;

/// One text message for the connection's writer; `terminal` ends the connection after it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonNetworkEventWireResponse {
    pub text: String,
    pub terminal: bool,
}

pub struct DaemonNetworkEventWireProtocol;

impl DaemonNetworkEventWireProtocol {
    pub fn validate(version: ProtocolVersion) -> TrailResult<()> {
        if version != ProtocolVersion::CURRENT {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "Network event streams speak another Trail protocol.",
            ));
        }
        Ok(())
    }
}

/// What a network event protocol needs to start.
pub struct DaemonNetworkEventWireSessionOptions {
    pub application: Arc<DaemonApplication>,
    pub connection_id: String,
    pub selected_version: ProtocolVersion,
    /// `X-Trail-Client-Name` of the upgrade; the stream's owner carries it.
    pub client_name: Option<String>,
    pub maximum_message_bytes: usize,
    pub logger: Logger,
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

/// `network.events.open` as the daemon reads it: fields it does not know are left alone.
#[derive(Deserialize)]
struct OpenRequest {
    #[serde(rename = "type")]
    _type: String,
    #[serde(rename = "requestId")]
    request_id: String,
    #[serde(rename = "deviceId")]
    device_id: String,
    #[serde(rename = "trafficId")]
    traffic_id: String,
    #[serde(rename = "clientKind")]
    client_kind: String,
    #[serde(rename = "clientInstanceId")]
    client_instance_id: String,
}

#[derive(Deserialize)]
struct CloseRequest {
    #[serde(rename = "type")]
    _type: String,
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
    #[serde(rename = "streamId")]
    stream_id: &'a str,
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "sessionId")]
    session_id: &'a str,
    generation: u64,
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
}

#[derive(Serialize)]
struct TrafficEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    #[serde(rename = "streamId")]
    stream_id: &'a str,
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
    event: &'a NetworkEvent,
}

#[derive(Serialize)]
struct DroppedEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    #[serde(rename = "streamId")]
    stream_id: &'a str,
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
    count: i64,
}

#[derive(Serialize)]
struct ClosedEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    #[serde(rename = "streamId")]
    stream_id: &'a str,
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
    reason: &'static str,
}

#[derive(Serialize)]
struct ErrorPayload<'a> {
    code: &'a str,
    message: &'a str,
    retryable: bool,
}

#[derive(Serialize)]
struct ErrorEvent<'a> {
    version: ProtocolVersion,
    sequence: i64,
    r#type: &'static str,
    #[serde(rename = "correlationId")]
    correlation_id: &'a str,
    #[serde(rename = "streamId", skip_serializing_if = "Option::is_none")]
    stream_id: Option<&'a str>,
    #[serde(rename = "deviceId", skip_serializing_if = "Option::is_none")]
    device_id: Option<&'a str>,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none")]
    traffic_id: Option<&'a str>,
    error: ErrorPayload<'a>,
}

/// Why the protocol gave up on the connection.
enum StreamError {
    Trail(TrailError),
    /// A message did not decode.
    Decoding,
    /// An event could not be encoded.
    Encoding,
}

impl From<TrailError> for StreamError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

#[derive(Clone)]
enum Phase {
    AwaitingOpen,
    Opening,
    Streaming(Arc<NetworkEventStreamController>),
    Closing,
    Terminal,
}

/// What ending the stream takes, decided with the phase it ends from.
enum Ending {
    Stream(Arc<NetworkEventStreamController>),
    Opening,
    Nothing,
}

struct StreamState {
    phase: Phase,
    sequence: i64,
    correlation_id: String,
    identity: Option<NetworkEventStreamOpened>,
    pending_termination: Option<NetworkEventStreamCloseReason>,
}

impl StreamState {
    fn next_sequence(&mut self) -> i64 {
        self.sequence += 1;
        self.sequence
    }
}

/// One connection's network event stream: `network.events.open` first, then the traffic's
/// events, until `network.events.close`, the end of the traffic or the client leaves.
///
/// The client's messages and the events are read by two callers. Each step that only changes the
/// protocol's state happens at once; a step that waits on the device or the stream waits outside
/// it and finds out afterwards whether the stream ended meanwhile.
pub struct DaemonNetworkEventWireSession {
    application: Arc<DaemonApplication>,
    connection_id: String,
    selected_version: ProtocolVersion,
    client_name: Option<String>,
    maximum_message_bytes: usize,
    logger: Logger,
    state: Mutex<StreamState>,
    /// The opening ended, one way or the other.
    opening_ended: Notify,
}

impl DaemonNetworkEventWireSession {
    pub fn new(options: DaemonNetworkEventWireSessionOptions) -> TrailResult<Self> {
        let DaemonNetworkEventWireSessionOptions {
            application,
            connection_id,
            selected_version,
            client_name,
            maximum_message_bytes,
            logger,
        } = options;
        if connection_id.is_empty() || maximum_message_bytes == 0 {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network event wire config is invalid."));
        }
        DaemonNetworkEventWireProtocol::validate(selected_version)?;
        Ok(Self {
            application,
            state: Mutex::new(StreamState {
                phase: Phase::AwaitingOpen,
                sequence: 0,
                correlation_id: connection_id.clone(),
                identity: None,
                pending_termination: None,
            }),
            connection_id,
            selected_version,
            client_name,
            maximum_message_bytes,
            logger,
            opening_ended: Notify::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, StreamState> {
        locked(&self.state)
    }

    /// Answers one text message from the client: `None` when there is nothing to send. An error is
    /// an answer that could not be encoded within the message limit.
    pub async fn receive_text(&self, text: &str) -> TrailResult<Option<DaemonNetworkEventWireResponse>> {
        if text.len() > self.maximum_message_bytes {
            return self.fail(StreamError::Trail(invalid("frame_size"))).await;
        }
        match self.dispatch(text).await {
            Ok(response) => Ok(response),
            Err(error) => self.fail(error).await,
        }
    }

    /// The protocol carries no binary message.
    pub async fn receive_binary(&self) -> TrailResult<Option<DaemonNetworkEventWireResponse>> {
        self.fail(StreamError::Trail(invalid("frame_type"))).await
    }

    /// The stream's next event, waiting for the stream to open first; `None` once nothing more
    /// comes. One caller at a time.
    pub async fn next_event(&self) -> TrailResult<Option<DaemonNetworkEventWireResponse>> {
        let Some(controller) = self.opened_controller().await else { return Ok(None) };
        let Some(delivery) = controller.next().await else { return Ok(None) };
        let reason = {
            let mut state = self.state();
            let identity = match (&state.phase, &state.identity) {
                (Phase::Streaming(_), Some(identity)) => identity.clone(),
                _ => return Ok(None),
            };
            match delivery {
                NetworkEventDelivery::Event(event) => {
                    let sequence = state.next_sequence();
                    let event = TrafficEvent {
                        version: self.selected_version,
                        sequence,
                        r#type: "network.events.event",
                        correlation_id: &state.correlation_id,
                        stream_id: &identity.stream_id,
                        device_id: identity.session.device_id.as_str(),
                        traffic_id: &identity.traffic_id,
                        event: &*event,
                    };
                    return self.encode(&event, false).map(Some);
                }
                NetworkEventDelivery::Dropped(count) => {
                    let sequence = state.next_sequence();
                    let event = DroppedEvent {
                        version: self.selected_version,
                        sequence,
                        r#type: "network.events.dropped",
                        correlation_id: &state.correlation_id,
                        stream_id: &identity.stream_id,
                        device_id: identity.session.device_id.as_str(),
                        traffic_id: &identity.traffic_id,
                        count,
                    };
                    return self.encode(&event, false).map(Some);
                }
                NetworkEventDelivery::Closed(reason) => reason,
            }
        };
        let release = controller.close(reason).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        self.encode_closed(&mut state, &release).map(Some)
    }

    /// The client left.
    pub async fn disconnect(&self) {
        self.close_for_transport(NetworkEventStreamCloseReason::Disconnected).await;
    }

    /// The connection's handler was cancelled.
    pub async fn cancel(&self) {
        self.close_for_transport(NetworkEventStreamCloseReason::Cancelled).await;
    }

    /// The controller of the open stream, once the opening ended; `None` when the stream did not
    /// open or ended already.
    async fn opened_controller(&self) -> Option<Arc<NetworkEventStreamController>> {
        loop {
            let ended = self.opening_ended.notified();
            tokio::pin!(ended);
            ended.as_mut().enable();
            match &self.state().phase {
                Phase::Streaming(controller) => return Some(controller.clone()),
                Phase::Closing | Phase::Terminal => return None,
                Phase::AwaitingOpen | Phase::Opening => {}
            }
            ended.await;
        }
    }

    async fn dispatch(&self, text: &str) -> Result<Option<DaemonNetworkEventWireResponse>, StreamError> {
        let discriminator = decode_inbound::<Discriminator>(text).map_err(|_| StreamError::Decoding)?;
        let streaming = {
            let mut state = self.state();
            match &state.phase {
                Phase::AwaitingOpen => {
                    if discriminator.r#type != "network.events.open" {
                        return Err(invalid("first_message").into());
                    }
                    state.phase = Phase::Opening;
                    None
                }
                Phase::Streaming(controller) => {
                    if discriminator.r#type != "network.events.close" {
                        return Err(invalid("message_type").into());
                    }
                    Some(controller.clone())
                }
                Phase::Opening | Phase::Closing | Phase::Terminal => return Err(invalid("connection_state").into()),
            }
        };
        match streaming {
            None => self.open(text).await,
            Some(controller) => self.close(text, &controller).await.map(Some),
        }
    }

    async fn open(&self, text: &str) -> Result<Option<DaemonNetworkEventWireResponse>, StreamError> {
        let request = decode_inbound::<OpenRequest>(text).map_err(|_| StreamError::Decoding)?;
        require_token(&request.request_id, "requestId")?;
        require_token(&request.device_id, "deviceId")?;
        require_token(&request.traffic_id, "trafficId")?;
        require_token(&request.client_instance_id, "clientInstanceId")?;
        self.state().correlation_id = request.request_id.clone();
        // `daemon` is the daemon's own kind (deviceDrivers leaves it out): never from the wire.
        let client_kind = match client_kind(&request.client_kind) {
            Some(kind) if kind != ClientKind::Daemon => kind,
            _ => return Err(invalid("clientKind").into()),
        };
        let device_id =
            self.application.resolve_device_selector(&request.device_id, DeviceSelectionScope::Started).await?;
        let owner = SessionOwnerRequest::new(
            client_kind,
            &request.client_instance_id,
            "tools.network.events",
            &request.request_id,
            self.client_name.as_deref(),
        )?;
        let controller = self
            .application
            .open_network_event_stream(&self.connection_id, &device_id, &request.traffic_id, &owner)
            .await?;

        let pending_termination = {
            let mut state = self.state();
            match state.pending_termination {
                Some(reason) => {
                    state.phase = Phase::Closing;
                    Some(reason)
                }
                None => {
                    let opened = controller.opened.clone();
                    state.identity = Some(opened.clone());
                    state.phase = Phase::Streaming(controller.clone());
                    self.opening_ended.notify_waiters();
                    let sequence = state.next_sequence();
                    let event = OpenedEvent {
                        version: self.selected_version,
                        sequence,
                        r#type: "network.events.opened",
                        correlation_id: &state.correlation_id,
                        stream_id: &opened.stream_id,
                        device_id: opened.session.device_id.as_str(),
                        session_id: &opened.session.session_id,
                        generation: opened.session.generation,
                        traffic_id: &opened.traffic_id,
                    };
                    return self.encode(&event, false).map(Some).map_err(StreamError::Trail);
                }
            }
        };
        if let Some(reason) = pending_termination {
            controller.close(reason).await;
            self.state().phase = Phase::Terminal;
            self.opening_ended.notify_waiters();
        }
        Ok(None)
    }

    async fn close(
        &self,
        text: &str,
        controller: &Arc<NetworkEventStreamController>,
    ) -> Result<DaemonNetworkEventWireResponse, StreamError> {
        let request = decode_inbound::<CloseRequest>(text).map_err(|_| StreamError::Decoding)?;
        require_token(&request.request_id, "requestId")?;
        {
            let mut state = self.state();
            // The stream may have ended while the message was read.
            if !matches!(state.phase, Phase::Streaming(_)) {
                return Err(invalid("connection_state").into());
            }
            state.correlation_id = request.request_id;
            state.phase = Phase::Closing;
        }
        let release = controller.close(NetworkEventStreamCloseReason::ClientRequest).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        self.opening_ended.notify_waiters();
        self.encode_closed(&mut state, &release).map_err(StreamError::Trail)
    }

    async fn fail(&self, source: StreamError) -> TrailResult<Option<DaemonNetworkEventWireResponse>> {
        let error = normalize(source);
        let reason = if error.code == TrailErrorCode::Cancelled {
            NetworkEventStreamCloseReason::Cancelled
        } else {
            NetworkEventStreamCloseReason::Invalidated
        };
        let ending = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::Streaming(controller) => {
                    state.phase = Phase::Closing;
                    Ending::Stream(controller)
                }
                Phase::Opening => Ending::Opening,
                Phase::AwaitingOpen => Ending::Nothing,
                Phase::Closing | Phase::Terminal => return Ok(None),
            }
        };
        match ending {
            Ending::Stream(controller) => {
                controller.close(reason).await;
            }
            Ending::Opening => {
                self.application.terminate_pending_network_event_open(&self.connection_id);
            }
            Ending::Nothing => {}
        }
        let mut state = self.state();
        state.phase = Phase::Terminal;
        self.opening_ended.notify_waiters();
        self.logger.debug(
            "Network event stream terminated with a protocol error",
            &[("connection", LogValue::id(&self.connection_id)), ("error.code", LogValue::public(error.code.as_str()))],
        );
        let sequence = state.next_sequence();
        let identity = state.identity.clone();
        let event = ErrorEvent {
            version: self.selected_version,
            sequence,
            r#type: "network.events.error",
            correlation_id: &state.correlation_id,
            stream_id: identity.as_ref().map(|identity| identity.stream_id.as_str()),
            device_id: identity.as_ref().map(|identity| identity.session.device_id.as_str()),
            traffic_id: identity.as_ref().map(|identity| identity.traffic_id.as_str()),
            error: ErrorPayload { code: error.code.as_str(), message: &error.message, retryable: error.retryable },
        };
        self.encode(&event, true).map(Some)
    }

    async fn close_for_transport(&self, reason: NetworkEventStreamCloseReason) {
        let ending = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::Streaming(controller) => {
                    state.phase = Phase::Closing;
                    Ending::Stream(controller)
                }
                Phase::Opening => {
                    state.pending_termination.get_or_insert(reason);
                    Ending::Opening
                }
                Phase::AwaitingOpen => {
                    state.phase = Phase::Terminal;
                    self.opening_ended.notify_waiters();
                    return;
                }
                Phase::Closing | Phase::Terminal => return,
            }
        };
        match ending {
            Ending::Stream(controller) => {
                controller.close(reason).await;
                self.state().phase = Phase::Terminal;
            }
            Ending::Opening => {
                self.application.terminate_pending_network_event_open(&self.connection_id);
            }
            Ending::Nothing => {}
        }
    }

    fn encode_closed(
        &self,
        state: &mut StreamState,
        release: &NetworkEventStreamRelease,
    ) -> TrailResult<DaemonNetworkEventWireResponse> {
        let sequence = state.next_sequence();
        let event = ClosedEvent {
            version: self.selected_version,
            sequence,
            r#type: "network.events.closed",
            correlation_id: &state.correlation_id,
            stream_id: &release.stream_id,
            device_id: release.device_id.as_str(),
            traffic_id: &release.traffic_id,
            reason: release.reason.as_str(),
        };
        self.encode(&event, true)
    }

    fn encode<T: Serialize>(&self, model: &T, terminal: bool) -> TrailResult<DaemonNetworkEventWireResponse> {
        let text = wire_json(model).map_err(|_| normalize(StreamError::Encoding))?;
        if text.len() > self.maximum_message_bytes {
            return Err(TrailError::new(TrailErrorCode::Internal, "Network event encoding exceeded its limit."));
        }
        Ok(DaemonNetworkEventWireResponse { text, terminal })
    }
}

/// `raw` as a client kind, when it names one.
fn client_kind(raw: &str) -> Option<ClientKind> {
    serde_json::from_value(serde_json::Value::String(raw.to_owned())).ok()
}

fn require_token(value: &str, field: &str) -> Result<(), StreamError> {
    if value.is_empty() || value.len() > 512 || value.trim() != value {
        return Err(invalid(field).into());
    }
    Ok(())
}

fn invalid(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The Network event message is invalid.").detail("field", field)
}

fn normalize(error: StreamError) -> TrailError {
    match error {
        StreamError::Trail(error) => error,
        StreamError::Decoding => invalid("message"),
        StreamError::Encoding => {
            TrailError::new(TrailErrorCode::Internal, "The daemon could not stream Network events.")
        }
    }
}
