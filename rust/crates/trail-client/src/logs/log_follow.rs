//! The `logs.follow` protocol: one native log producer per connection, its Session leased until the
//! connection closes. There is no replay and no reconnect.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use tokio::sync::watch;
use trail_api::{ClientKind, LogFollowClose, LogFollowOpen, ProtocolVersion};
use trail_base::{Buffering, Yielded};
use trail_client_models::{
    LogBackfillContract, LogBackfillScope, LogEntry, LogFollowDropReason, LogFollowEvent, LogFollowOpened, LogSource,
    SessionSnapshot,
};

use super::log_follow_socket::system_factory;
use crate::channel::{
    ChannelEventSender, ChannelEvents, ChannelMessage, ChannelSocket, ChannelSocketFactory, MAXIMUM_EVENT_BYTES,
    channel_events, decode, encode, model_error, new_request_id, require_channel_identity, require_resolved_device_id,
};
use crate::{DaemonEndpoint, TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

const ENCODING_FAILURE: &str = "The log follow request could not be encoded.";

/// A running follow: what the daemon opened, its events, and the way to end it.
pub struct LogFollow {
    pub opened: LogFollowOpened,
    pub events: ChannelEvents<LogFollowEvent>,
    closer: LogFollowCloser,
}

impl LogFollow {
    /// Asks the daemon to stop and waits for the follow to end.
    pub async fn close(&self) -> TrailClientResult<()> {
        self.closer.close().await
    }

    /// Closes the follow while `events` is being read.
    pub fn closer(&self) -> LogFollowCloser {
        self.closer.clone()
    }
}

#[derive(Clone)]
pub struct LogFollowCloser(Arc<FollowState>);

#[derive(Default)]
struct Progress {
    close_sent: bool,
    terminal: bool,
}

struct FollowState {
    socket: Arc<dyn ChannelSocket>,
    protocol_version: ProtocolVersion,
    correlation_id: String,
    events: ChannelEventSender<LogFollowEvent>,
    progress: Mutex<Progress>,
    /// How the reader ended, once it did.
    ended: watch::Sender<Option<TrailClientResult<()>>>,
}

impl FollowState {
    fn progress(&self) -> MutexGuard<'_, Progress> {
        self.progress.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

impl LogFollowCloser {
    pub async fn close(&self) -> TrailClientResult<()> {
        let state = &self.0;
        let send = {
            let mut progress = state.progress();
            let send = !progress.terminal && !progress.close_sent;
            progress.close_sent |= send;
            send
        };
        if send {
            let close = LogFollowClose { r#type: "logs.close".to_owned(), request_id: new_request_id() };
            state.socket.send(encode(&close, ENCODING_FAILURE)?).await?;
        }
        // A follow that already ended reported its failure through `events`.
        if state.ended.borrow().is_some() {
            return Ok(());
        }
        let mut ended = state.ended.subscribe();
        match ended.wait_for(Option::is_some).await {
            Ok(result) => result.clone().unwrap_or(Ok(())),
            // The sender lives in `state`, so it cannot be gone while this waits.
            Err(_) => Ok(()),
        }
    }
}

fn protocol_error(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon sent an invalid log follow event.")
        .detail("field", field)
}

/// A frame that is not the JSON it announces fails the connection, not the protocol.
fn read<T: DeserializeOwned>(text: &str) -> TrailClientResult<T> {
    decode(text).ok_or_else(|| {
        TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The log follow connection failed.")
            .retryable(true)
    })
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

async fn receive_text(socket: &dyn ChannelSocket) -> TrailClientResult<String> {
    match socket.receive().await? {
        ChannelMessage::Text(text) => Ok(text),
        ChannelMessage::Binary(_) => Err(protocol_error("frame_type")),
    }
}

fn discriminator(text: &str) -> TrailClientResult<String> {
    if text.len() > MAXIMUM_EVENT_BYTES {
        return Err(protocol_error("frame_size"));
    }
    Ok(read::<Discriminator>(text)?.r#type)
}

fn require_envelope(
    version: ProtocolVersion,
    sequence: i64,
    expected_sequence: u64,
    protocol_version: ProtocolVersion,
) -> TrailClientResult<()> {
    if u64::try_from(sequence) == Ok(expected_sequence) && version == protocol_version {
        return Ok(());
    }
    Err(protocol_error("version_or_sequence"))
}

fn decode_event(state: &FollowState, text: &str, expected_sequence: u64) -> TrailClientResult<LogFollowEvent> {
    let require = |version, sequence, correlation_id: &str| {
        require_envelope(version, sequence, expected_sequence, state.protocol_version)?;
        if correlation_id != state.correlation_id {
            return Err(protocol_error("event_identity"));
        }
        Ok(())
    };
    let sequence = expected_sequence;
    match discriminator(text)?.as_str() {
        "logs.entry" => {
            let event: trail_api::LogFollowEntryEvent = read(text)?;
            require(event.version, event.sequence, &event.correlation_id)?;
            let entry = LogEntry::try_from(event.entry).map_err(model_error)?;
            Ok(LogFollowEvent::Entry { sequence, entry: Box::new(entry) })
        }
        "logs.dropped" => {
            // An unknown reason does not decode, so it is reported like a count that is not positive.
            let event: trail_api::LogFollowDroppedEvent = decode(text).ok_or_else(|| protocol_error("drop"))?;
            require(event.version, event.sequence, &event.correlation_id)?;
            let reason = LogFollowDropReason::from_raw(event.reason.as_str());
            match reason {
                Some(reason) if event.count > 0 => {
                    Ok(LogFollowEvent::Dropped { sequence, count: event.count, reason })
                }
                _ => Err(protocol_error("drop")),
            }
        }
        "logs.closed" => {
            let event: trail_api::LogFollowClosedEvent = read(text)?;
            require(event.version, event.sequence, &event.correlation_id)?;
            Ok(LogFollowEvent::Closed { sequence, reason: event.reason })
        }
        "logs.error" => {
            let event: trail_api::LogFollowErrorEvent = read(text)?;
            require(event.version, event.sequence, &event.correlation_id)?;
            Err(event.error.into())
        }
        _ => Err(protocol_error("event_type")),
    }
}

async fn receive_events(state: &FollowState) -> TrailClientResult<()> {
    let mut expected_sequence = 2_u64;
    loop {
        let text = receive_text(state.socket.as_ref()).await?;
        let event = decode_event(state, &text, expected_sequence)?;
        expected_sequence = expected_sequence.saturating_add(1);
        let closed = matches!(event, LogFollowEvent::Closed { .. });
        match state.events.send(event) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The log follow consumer could not keep up with the daemon.",
                )
                .retryable(true));
            }
            Yielded::Terminated(_) => {
                return Err(TrailClientError::new(TrailClientErrorCode::Cancelled, "The log follow was cancelled."));
            }
        }
        if closed {
            return Ok(());
        }
    }
}

/// What a follow asks for.
struct FollowRequest<'a> {
    device_id: &'a str,
    scope: LogBackfillScope,
    application_id: Option<&'a str>,
    source: Option<LogSource>,
    client_kind: ClientKind,
    client_instance_id: &'a str,
}

fn open_text(endpoint: &DaemonEndpoint, request: &FollowRequest<'_>, request_id: &str) -> TrailClientResult<String> {
    let scope = match request.scope {
        LogBackfillScope::Device => trail_api::LogBackfillScope::Device,
        LogBackfillScope::Application => trail_api::LogBackfillScope::Application,
    };
    let open = LogFollowOpen {
        version: endpoint.protocol_version,
        r#type: "logs.follow".to_owned(),
        request_id: request_id.to_owned(),
        device_id: request.device_id.to_owned(),
        client_kind: request.client_kind,
        client_instance_id: request.client_instance_id.to_owned(),
        scope,
        application_id: request.application_id.map(str::to_owned),
    };
    let mut message = serde_json::to_value(&open)
        .map_err(|_| TrailClientError::new(TrailClientErrorCode::Internal, ENCODING_FAILURE))?;
    // The daemon reads `source`, which the generated message does not carry.
    if let Some(source) = request.source {
        message["source"] = source.as_str().into();
    }
    encode(&message, ENCODING_FAILURE)
}

fn decode_opened(
    text: &str,
    endpoint: &DaemonEndpoint,
    request: &FollowRequest<'_>,
    request_id: &str,
) -> TrailClientResult<LogFollowOpened> {
    let kind = discriminator(text)?;
    if kind == "logs.error" {
        let event: trail_api::LogFollowErrorEvent = read(text)?;
        require_envelope(event.version, event.sequence, 1, endpoint.protocol_version)?;
        return Err(event.error.into());
    }
    if kind != "logs.opened" {
        return Err(protocol_error("first_event"));
    }
    let event: trail_api::LogFollowOpenedEvent = read(text)?;
    require_envelope(event.version, event.sequence, 1, endpoint.protocol_version)?;
    if event.correlation_id != request_id
        || event.scope.as_str() != request.scope.as_str()
        || event.application_id.as_deref() != request.application_id
    {
        return Err(protocol_error("opened_identity"));
    }
    let session = SessionSnapshot::try_from(event.session).map_err(model_error)?;
    require_resolved_device_id(&session.device_id, "logs.follow")?;
    if session.daemon_boot_id != endpoint.daemon_boot_id {
        return Err(protocol_error("opened_session"));
    }
    Ok(LogFollowOpened { session, scope: request.scope, application_id: request.application_id.map(str::to_owned) })
}

async fn open(
    endpoint: &DaemonEndpoint,
    request: &FollowRequest<'_>,
    factory: &dyn ChannelSocketFactory,
) -> TrailClientResult<LogFollow> {
    let request_id = new_request_id();
    let socket = factory.connect(endpoint).await?;
    let opened = async {
        socket.send(open_text(endpoint, request, &request_id)?).await?;
        let first = receive_text(socket.as_ref()).await?;
        decode_opened(&first, endpoint, request, &request_id)
    }
    .await;
    let opened = match opened {
        Ok(opened) => opened,
        Err(error) => {
            socket.close().await;
            return Err(error);
        }
    };
    let (events_sender, events) = channel_events(Buffering::Oldest(256));
    let state = Arc::new(FollowState {
        socket,
        protocol_version: endpoint.protocol_version,
        correlation_id: request_id,
        events: events_sender,
        progress: Mutex::default(),
        ended: watch::Sender::new(None),
    });
    let reading = state.clone();
    tokio::spawn(async move {
        let result = receive_events(&reading).await;
        reading.progress().terminal = true;
        reading.events.finish(result.clone());
        reading.socket.close().await;
        reading.ended.send_replace(Some(result));
    });
    Ok(LogFollow { opened, events, closer: LogFollowCloser(state) })
}

impl TrailClient {
    /// Opens one forward-only native log producer and keeps its Session leased until it ends.
    pub async fn follow_logs(
        &self,
        device_id: &str,
        scope: LogBackfillScope,
        application_id: Option<&str>,
        source: Option<LogSource>,
    ) -> TrailClientResult<LogFollow> {
        require_channel_identity(&self.client_instance_id, device_id)?;
        LogBackfillContract::validate_request(scope, application_id, 1, 1).map_err(model_error)?;
        let factory = system_factory();
        let factory = &factory;
        self.with_ensured_endpoint(|endpoint| async move {
            let request = FollowRequest {
                device_id,
                scope,
                application_id,
                source,
                client_kind: self.client_kind,
                client_instance_id: &self.client_instance_id,
            };
            open(&endpoint, &request, factory).await
        })
        .await
    }
}

/// Opens a device follow over a test's socket.
#[cfg(test)]
pub(super) async fn open_device_follow(
    endpoint: &DaemonEndpoint,
    device_id: &str,
    factory: &dyn ChannelSocketFactory,
) -> TrailClientResult<LogFollow> {
    let request = FollowRequest {
        device_id,
        scope: LogBackfillScope::Device,
        application_id: None,
        source: None,
        client_kind: ClientKind::Test,
        client_instance_id: "log-follow-selector",
    };
    open(endpoint, &request, factory).await
}
