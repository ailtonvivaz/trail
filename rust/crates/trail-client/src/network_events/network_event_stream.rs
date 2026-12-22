//! The `network.events` protocol: bounded live events of one configured capture, the Session leased
//! for as long as the connection stays open.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use trail_api::{
    ClientKind, NetworkEventEnvelope, NetworkEventsClose, NetworkEventsClosed, NetworkEventsCommonVersion,
    NetworkEventsDropped, NetworkEventsError, NetworkEventsOpen, NetworkEventsOpenClientKind, NetworkEventsOpened,
    ProtocolVersion,
};
use trail_base::{Buffering, Yielded, run_to_completion};
use trail_client_models::{
    NetworkEvent, NetworkEventStreamCloseReason, NetworkEventStreamEvent, NetworkEventStreamOpened,
};

use super::network_event_socket::system_factory;
use crate::channel::{
    ChannelEventSender, ChannelEvents, ChannelMessage, ChannelSocket, ChannelSocketFactory, MAXIMUM_EVENT_BYTES,
    channel_events, decode, encode, new_request_id, require_channel_identity, require_resolved_device_id,
};
use crate::{DaemonEndpoint, TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

const MAXIMUM_DISCRIMINATOR_BYTES: usize = 64;

/// An open stream. Dropping it requests the close that releases the Session.
pub struct NetworkEventStream {
    pub opened: NetworkEventStreamOpened,
    pub events: ChannelEvents<NetworkEventStreamEvent>,
    state: Arc<StreamState>,
}

impl NetworkEventStream {
    /// Requests a terminal close and releases the connection-scoped Session. Idempotent.
    pub async fn close(&self) -> TrailClientResult<()> {
        close(&self.state).await
    }

    /// Closes the stream while `events` is being read.
    pub fn closer(&self) -> NetworkEventStreamCloser {
        NetworkEventStreamCloser(self.state.clone())
    }
}

impl Drop for NetworkEventStream {
    fn drop(&mut self) {
        if self.state.outcome().is_some() {
            return;
        }
        // Outside a runtime the socket is dropped with it, which disconnects all the same.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let state = self.state.clone();
            runtime.spawn(async move {
                // The failure is already the end of the events.
                let _ = close(&state).await;
            });
        }
    }
}

#[derive(Clone)]
pub struct NetworkEventStreamCloser(Arc<StreamState>);

impl NetworkEventStreamCloser {
    pub async fn close(&self) -> TrailClientResult<()> {
        close(&self.0).await
    }
}

struct StreamState {
    socket: Arc<dyn ChannelSocket>,
    opened: NetworkEventStreamOpened,
    protocol_version: ProtocolVersion,
    events: ChannelEventSender<NetworkEventStreamEvent>,
    /// `None` while the stream is active.
    outcome: Mutex<Option<TrailClientResult<()>>>,
}

impl StreamState {
    fn outcome(&self) -> MutexGuard<'_, Option<TrailClientResult<()>>> {
        self.outcome.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

async fn finish(state: Arc<StreamState>, result: TrailClientResult<()>) {
    run_to_completion(async move {
        {
            let mut outcome = state.outcome();
            if outcome.is_some() {
                return;
            }
            *outcome = Some(result.clone());
        }
        state.socket.close().await;
        state.events.finish(result);
    })
    .await;
}

fn close_text() -> TrailClientResult<String> {
    let close = NetworkEventsClose { r#type: "network.events.close".to_owned(), request_id: new_request_id() };
    encode(&close, "The Network live event request could not be encoded.")
}

async fn close(state: &Arc<StreamState>) -> TrailClientResult<()> {
    let ended = state.outcome().clone();
    if let Some(result) = ended {
        return result;
    }
    let sent = match close_text() {
        Ok(text) => state.socket.send(text).await,
        Err(error) => Err(error),
    };
    finish(state.clone(), sent.clone()).await;
    sent
}

fn protocol_error(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon sent an invalid Network live event.")
        .detail("field", field)
}

fn read<T: DeserializeOwned>(text: &str, field: &str) -> TrailClientResult<T> {
    decode(text).ok_or_else(|| protocol_error(field))
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

/// The `error` object of `network.events.error`, which the contract leaves open.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ErrorPayload {
    code: String,
    message: String,
    retryable: bool,
    correlation_id: Option<String>,
    details: Option<Vec<trail_base::TrailErrorDetail>>,
    causes: Option<Vec<String>>,
}

/// The error an error event carries, `field` naming the event when its payload is not one.
fn daemon_error(event: NetworkEventsError, field: &str) -> TrailClientResult<TrailClientError> {
    let object = serde_json::Value::Object(event.error.into_iter().collect());
    let payload: ErrorPayload = serde_json::from_value(object).map_err(|_| protocol_error(field))?;
    let code = |raw: &str| TrailClientErrorCode::from_raw(raw).unwrap_or(TrailClientErrorCode::Internal);
    let mut error = TrailClientError::new(code(&payload.code), payload.message)
        .retryable(payload.retryable)
        .correlation_id(payload.correlation_id.unwrap_or(event.correlation_id));
    error.details = payload.details.unwrap_or_default();
    error.causes = payload.causes.unwrap_or_default().iter().map(|raw| code(raw)).collect();
    Ok(error)
}

fn require_common(
    version: &NetworkEventsCommonVersion,
    sequence: i64,
    expected_sequence: u64,
    protocol_version: ProtocolVersion,
) -> TrailClientResult<()> {
    let same_version =
        version.major == i64::from(protocol_version.major) && version.minor == i64::from(protocol_version.minor);
    if u64::try_from(sequence) == Ok(expected_sequence) && same_version {
        return Ok(());
    }
    Err(protocol_error("versionOrSequence"))
}

fn require_stream(
    stream_id: &str,
    device_id: &str,
    traffic_id: &str,
    opened: &NetworkEventStreamOpened,
) -> TrailClientResult<()> {
    if stream_id == opened.stream_id && device_id == opened.device_id && traffic_id == opened.traffic_id {
        return Ok(());
    }
    Err(protocol_error("streamIdentity"))
}

fn network_event(object: serde_json::Map<String, serde_json::Value>) -> TrailClientResult<NetworkEvent> {
    serde_json::from_value(serde_json::Value::Object(object)).map_err(|error| {
        // The model's own refusal of a shape reads as one; anything else is an unreadable event.
        if error.to_string().contains("invalid Network event") {
            TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon sent an invalid Network event.",
            )
        } else {
            protocol_error("event")
        }
    })
}

fn decode_active(state: &StreamState, text: &str, expected_sequence: u64) -> TrailClientResult<NetworkEventStreamEvent> {
    if text.len() > MAXIMUM_EVENT_BYTES {
        return Err(protocol_error("frameSize"));
    }
    let discriminator: Discriminator = read(text, "eventDiscriminator")?;
    if discriminator.r#type.is_empty() || discriminator.r#type.len() > MAXIMUM_DISCRIMINATOR_BYTES {
        return Err(protocol_error("eventType"));
    }
    let common = |version: &NetworkEventsCommonVersion, sequence| {
        require_common(version, sequence, expected_sequence, state.protocol_version)
    };
    let sequence = expected_sequence;
    match discriminator.r#type.as_str() {
        "network.events.event" => {
            let source: NetworkEventEnvelope = read(text, "event")?;
            let network_event = network_event(source.event.into_iter().collect())?;
            common(&source.version, source.sequence)?;
            require_stream(&source.stream_id, &source.device_id, &source.traffic_id, &state.opened)?;
            Ok(NetworkEventStreamEvent::Event { sequence, network_event: Box::new(network_event) })
        }
        "network.events.dropped" => {
            let source: NetworkEventsDropped = read(text, "dropped")?;
            let count = u64::try_from(source.count).map_err(|_| protocol_error("dropped"))?;
            common(&source.version, source.sequence)?;
            require_stream(&source.stream_id, &source.device_id, &source.traffic_id, &state.opened)?;
            if count == 0 {
                return Err(protocol_error("droppedCount"));
            }
            Ok(NetworkEventStreamEvent::Dropped { sequence, count })
        }
        "network.events.closed" => {
            let source: NetworkEventsClosed = read(text, "closed")?;
            let reason = NetworkEventStreamCloseReason::from_raw(source.reason.as_str())
                .ok_or_else(|| protocol_error("closed"))?;
            common(&source.version, source.sequence)?;
            require_stream(&source.stream_id, &source.device_id, &source.traffic_id, &state.opened)?;
            Ok(NetworkEventStreamEvent::Closed { sequence, reason })
        }
        "network.events.error" => {
            let source: NetworkEventsError = read(text, "error")?;
            common(&source.version, source.sequence)?;
            let (Some(stream_id), Some(device_id), Some(traffic_id)) =
                (&source.stream_id, &source.device_id, &source.traffic_id)
            else {
                return Err(protocol_error("activeErrorIdentity"));
            };
            require_stream(stream_id, device_id, traffic_id, &state.opened)?;
            Err(daemon_error(source, "error")?)
        }
        _ => Err(protocol_error("eventType")),
    }
}

async fn receive_text(socket: &dyn ChannelSocket) -> TrailClientResult<String> {
    match socket.receive().await? {
        ChannelMessage::Text(text) if text.len() <= MAXIMUM_EVENT_BYTES => Ok(text),
        ChannelMessage::Text(_) => Err(protocol_error("frameSize")),
        ChannelMessage::Binary(_) => Err(protocol_error("binaryFrame")),
    }
}

async fn receive_events(state: &StreamState) -> TrailClientResult<()> {
    let mut expected_sequence = 2_u64;
    while state.outcome().is_none() {
        let ChannelMessage::Text(text) = state.socket.receive().await? else {
            return Err(protocol_error("binaryFrame"));
        };
        let event = decode_active(state, &text, expected_sequence)?;
        expected_sequence = expected_sequence.checked_add(1).ok_or_else(|| protocol_error("sequenceOverflow"))?;
        let closed = matches!(event, NetworkEventStreamEvent::Closed { .. });
        match state.events.send(event) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The Network live event consumer fell behind.",
                )
                .retryable(true));
            }
            Yielded::Terminated(_) => break,
        }
        if closed {
            break;
        }
    }
    Ok(())
}

fn require_identity(value: &str, field: &str, maximum_bytes: usize) -> TrailClientResult<()> {
    if value.is_empty() || value.len() > maximum_bytes || value != value.trim() {
        return Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The Network live event identity is invalid.",
        )
        .detail("field", field));
    }
    Ok(())
}

fn decode_opened(
    text: &str,
    endpoint: &DaemonEndpoint,
    traffic_id: &str,
    request_id: &str,
) -> TrailClientResult<NetworkEventStreamOpened> {
    let discriminator: Discriminator = read(text, "firstFrame")?;
    if discriminator.r#type == "network.events.error" {
        let failure: NetworkEventsError = read(text, "firstError")?;
        require_common(&failure.version, failure.sequence, 1, endpoint.protocol_version)?;
        if failure.correlation_id != request_id
            || failure.stream_id.is_some()
            || failure.device_id.is_some()
            || failure.traffic_id.is_some()
        {
            return Err(protocol_error("firstErrorIdentity"));
        }
        return Err(daemon_error(failure, "firstError")?);
    }
    if discriminator.r#type != "network.events.opened" {
        return Err(protocol_error("firstEvent"));
    }
    let source: NetworkEventsOpened = read(text, "opened")?;
    let generation = u64::try_from(source.generation).map_err(|_| protocol_error("opened"))?;
    require_common(&source.version, source.sequence, 1, endpoint.protocol_version)?;
    if source.correlation_id != request_id || source.traffic_id != traffic_id {
        return Err(protocol_error("openedIdentity"));
    }
    require_resolved_device_id(&source.device_id, "network.events")?;
    require_identity(&source.stream_id, "streamId", 255)?;
    require_identity(&source.session_id, "sessionId", 255)?;
    Ok(NetworkEventStreamOpened {
        stream_id: source.stream_id,
        device_id: source.device_id,
        session_id: source.session_id,
        generation,
        traffic_id: source.traffic_id,
    })
}

/// The open message's own list of kinds; one outside it goes as `unknown`.
fn open_client_kind(kind: ClientKind) -> NetworkEventsOpenClientKind {
    match kind {
        ClientKind::Cli => NetworkEventsOpenClientKind::Cli,
        ClientKind::Desktop => NetworkEventsOpenClientKind::Desktop,
        ClientKind::Mcp => NetworkEventsOpenClientKind::Mcp,
        ClientKind::Test => NetworkEventsOpenClientKind::Test,
        ClientKind::Remote | ClientKind::Unknown | ClientKind::Daemon => NetworkEventsOpenClientKind::Unknown,
    }
}

async fn open(
    endpoint: &DaemonEndpoint,
    device_id: &str,
    traffic_id: &str,
    client_kind: ClientKind,
    client_instance_id: &str,
    factory: &dyn ChannelSocketFactory,
    request_id: &str,
) -> TrailClientResult<NetworkEventStream> {
    require_identity(device_id, "deviceId", 1_024)?;
    require_identity(traffic_id, "trafficId", 255)?;
    require_identity(client_instance_id, "clientInstanceId", 255)?;

    let socket = factory.connect(endpoint).await?;
    let request = NetworkEventsOpen {
        r#type: "network.events.open".to_owned(),
        request_id: request_id.to_owned(),
        device_id: device_id.to_owned(),
        traffic_id: traffic_id.to_owned(),
        client_kind: open_client_kind(client_kind),
        client_instance_id: client_instance_id.to_owned(),
    };
    let opened = async {
        socket.send(encode(&request, "The Network live event request could not be encoded.")?).await?;
        let first = receive_text(socket.as_ref()).await?;
        decode_opened(&first, endpoint, traffic_id, request_id)
    }
    .await;
    let opened = match opened {
        Ok(opened) => opened,
        Err(error) => {
            socket.close().await;
            return Err(error);
        }
    };
    let (events_sender, events) = channel_events(Buffering::Newest(512));
    let state = Arc::new(StreamState {
        socket,
        opened: opened.clone(),
        protocol_version: endpoint.protocol_version,
        events: events_sender,
        outcome: Mutex::new(None),
    });
    let receiving = state.clone();
    tokio::spawn(async move {
        let result = receive_events(&receiving).await;
        finish(receiving, result).await;
    });
    Ok(NetworkEventStream { opened, events, state })
}

impl TrailClient {
    /// Opens bounded live Network events for one configured capture.
    pub async fn open_network_events(
        &self,
        device_id: &str,
        traffic_id: &str,
    ) -> TrailClientResult<NetworkEventStream> {
        require_channel_identity(&self.client_instance_id, device_id)?;
        if traffic_id.is_empty() || traffic_id.len() > 255 || traffic_id != traffic_id.trim() {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "The Network capture ID is invalid.",
            )
            .detail("field", "trafficId"));
        }
        let factory = system_factory();
        let factory = &factory;
        self.with_ensured_endpoint(|endpoint| async move {
            open(
                &endpoint,
                device_id,
                traffic_id,
                self.client_kind,
                &self.client_instance_id,
                factory,
                &new_request_id(),
            )
            .await
        })
        .await
    }
}

/// Opens a stream over a test's socket.
#[cfg(test)]
pub(super) async fn open_with(
    endpoint: &DaemonEndpoint,
    device_id: &str,
    traffic_id: &str,
    factory: &dyn ChannelSocketFactory,
    request_id: &str,
) -> TrailClientResult<NetworkEventStream> {
    open(endpoint, device_id, traffic_id, ClientKind::Test, "network-events-client", factory, request_id).await
}
