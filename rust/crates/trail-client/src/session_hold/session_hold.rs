//! The `session.acquire` / `session.release` protocol: the first event acquires the Session, the
//! connection keeps the lease, and one terminal event ends it.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use tokio::sync::watch;
use trail_api::{ClientKind, ProtocolVersion, SessionHoldAcquire, SessionHoldRelease};
use trail_base::{Buffering, OnDrop, run_to_completion};
use trail_client_models::{SessionHoldEvent, SessionHoldReleaseReason, SessionSnapshot};

use super::session_hold_socket::system_factory;
use crate::channel::{
    ChannelEventSender, ChannelEvents, ChannelMessage, ChannelSocket, ChannelSocketFactory, MAXIMUM_EVENT_BYTES,
    channel_events, decode, encode, model_error, new_request_id, require_channel_identity,
};
use crate::{DaemonEndpoint, TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

/// A held Session: its events, and the way to give the lease back.
pub struct SessionHold {
    pub acquired_session: SessionSnapshot,
    pub events: ChannelEvents<SessionHoldEvent>,
    releaser: SessionHoldReleaser,
}

impl SessionHold {
    /// Releases the connection-scoped lease. Repeated calls are idempotent.
    pub async fn release(&self) -> TrailClientResult<()> {
        self.releaser.release().await
    }

    /// Releases the hold while `events` is being read.
    pub fn releaser(&self) -> SessionHoldReleaser {
        self.releaser.clone()
    }
}

#[derive(Clone)]
pub struct SessionHoldReleaser(Arc<HoldState>);

enum Phase {
    Active,
    Releasing(String),
    Terminal,
}

struct HoldState {
    socket: Arc<dyn ChannelSocket>,
    protocol_version: ProtocolVersion,
    device_id: String,
    session_id: String,
    events: ChannelEventSender<SessionHoldEvent>,
    phase: Mutex<Phase>,
    outcome: watch::Sender<Option<Result<(), TrailClientError>>>,
}

impl HoldState {
    fn phase(&self) -> MutexGuard<'_, Phase> {
        self.phase.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    async fn wait_for_terminal(&self) -> TrailClientResult<()> {
        let mut outcome = self.outcome.subscribe();
        match outcome.wait_for(Option::is_some).await {
            Ok(result) => result.clone().unwrap_or(Ok(())),
            // The sender lives in `self`, so it cannot be gone while this waits.
            Err(_) => Err(cancelled_release()),
        }
    }
}

/// Ends the hold once: closes the socket, ends the events and wakes every waiting release.
async fn finish(state: Arc<HoldState>, result: Result<(), TrailClientError>) {
    run_to_completion(async move {
        {
            let mut phase = state.phase();
            if matches!(*phase, Phase::Terminal) {
                return;
            }
            *phase = Phase::Terminal;
        }
        state.socket.close().await;
        state.events.finish(result.clone());
        state.outcome.send_replace(Some(result));
    })
    .await;
}

fn cancelled_release() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Cancelled, "The Session hold release was cancelled.")
}

impl SessionHoldReleaser {
    /// Releases the connection-scoped lease. Repeated calls are idempotent. Dropping the future
    /// closes the connection, which releases the lease too.
    pub async fn release(&self) -> TrailClientResult<()> {
        let state = &self.0;
        // `None` once the hold ended; `Some(None)` while another caller is releasing it.
        let releasing = {
            let mut phase = state.phase();
            match *phase {
                Phase::Active => {
                    let request_id = new_request_id();
                    *phase = Phase::Releasing(request_id.clone());
                    Some(Some(request_id))
                }
                Phase::Releasing(_) => Some(None),
                Phase::Terminal => None,
            }
        };
        let Some(request_id) = releasing else {
            return state.wait_for_terminal().await;
        };
        let abandoned = state.clone();
        let cancellation = OnDrop::new(move || {
            // Outside a runtime the socket is dropped with it, which disconnects all the same.
            if let Ok(runtime) = tokio::runtime::Handle::try_current() {
                runtime.spawn(finish(abandoned, Err(cancelled_release())));
            }
        });
        if let Some(request_id) = request_id {
            let message = SessionHoldRelease { r#type: "session.release".to_owned(), request_id };
            let sent = match encode(&message, "The Session release message could not be encoded.") {
                Ok(text) => state.socket.send(text).await,
                Err(error) => Err(error),
            };
            if let Err(error) = sent {
                finish(state.clone(), Err(error)).await;
            }
        }
        let result = state.wait_for_terminal().await;
        cancellation.disarm();
        result
    }
}

fn protocol_error(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon sent an invalid Session hold event.")
        .detail("field", field)
}

fn read<T: DeserializeOwned>(text: &str, field: &str) -> TrailClientResult<T> {
    decode(text).ok_or_else(|| protocol_error(field))
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

async fn receive_text(socket: &dyn ChannelSocket) -> TrailClientResult<String> {
    match socket.receive().await? {
        ChannelMessage::Text(text) if text.len() <= MAXIMUM_EVENT_BYTES => Ok(text),
        ChannelMessage::Text(_) => Err(protocol_error("frame_size")),
        ChannelMessage::Binary(_) => Err(protocol_error("binary_frame")),
    }
}

fn require_version(received: ProtocolVersion, expected: ProtocolVersion) -> TrailClientResult<()> {
    if received == expected {
        return Ok(());
    }
    Err(TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The Session hold selected an incompatible protocol version.",
    ))
}

fn is_sequence(received: i64, expected: u64) -> bool {
    u64::try_from(received) == Ok(expected)
}

/// The first frame: `session.acquired` answering `request_id`, or the error that refused it.
fn decode_first(
    text: &str,
    endpoint: &DaemonEndpoint,
    request_id: &str,
) -> TrailClientResult<(String, SessionSnapshot)> {
    let discriminator: Discriminator = read(text, "first_frame")?;
    if discriminator.r#type == "error" {
        let event: trail_api::SessionErrorEvent = read(text, "first_error")?;
        if !is_sequence(event.sequence, 1) {
            return Err(protocol_error("first_sequence"));
        }
        require_version(event.version, endpoint.protocol_version)?;
        return Err(event.error.into());
    }
    if discriminator.r#type != "session.acquired" {
        return Err(protocol_error("first_event"));
    }
    let acquired: trail_api::SessionAcquiredEvent = read(text, "first_acquired")?;
    if !is_sequence(acquired.sequence, 1) {
        return Err(protocol_error("first_sequence"));
    }
    require_version(acquired.version, endpoint.protocol_version)?;
    if acquired.correlation_id != request_id {
        return Err(protocol_error("acquired_correlation_id"));
    }
    let session = SessionSnapshot::try_from(acquired.session).map_err(model_error)?;
    if session.daemon_boot_id != endpoint.daemon_boot_id {
        return Err(protocol_error("acquired_daemon_boot_id"));
    }
    Ok((acquired.correlation_id, session))
}

fn decode_event(
    state: &HoldState,
    text: &str,
    expected_sequence: u64,
    release_correlation_id: Option<&str>,
) -> TrailClientResult<SessionHoldEvent> {
    let discriminator: Discriminator = read(text, "event_frame")?;
    match discriminator.r#type.as_str() {
        "session.released" => {
            let source: trail_api::SessionReleasedEvent = read(text, "released_event")?;
            if !is_sequence(source.sequence, expected_sequence) {
                return Err(protocol_error("sequence"));
            }
            require_version(source.version, state.protocol_version)?;
            if release_correlation_id.is_some_and(|expected| source.correlation_id != expected) {
                return Err(protocol_error("released_correlation_id"));
            }
            if source.device_id != state.device_id {
                return Err(protocol_error("released_device_id"));
            }
            if source.session_id != state.session_id {
                return Err(protocol_error("released_session_id"));
            }
            let reason = SessionHoldReleaseReason::from_raw(source.reason.as_str())
                .ok_or_else(|| protocol_error("release_reason"))?;
            Ok(SessionHoldEvent::Released {
                sequence: expected_sequence,
                correlation_id: source.correlation_id,
                device_id: source.device_id,
                session_id: source.session_id,
                reason,
            })
        }
        "error" => {
            let source: trail_api::SessionErrorEvent = read(text, "error_event")?;
            if !is_sequence(source.sequence, expected_sequence) {
                return Err(protocol_error("sequence"));
            }
            require_version(source.version, state.protocol_version)?;
            Err(source.error.into())
        }
        _ => Err(protocol_error("event_type")),
    }
}

async fn receive_events(state: Arc<HoldState>) -> TrailClientResult<()> {
    let mut next_sequence = 2_u64;
    loop {
        let text = receive_text(state.socket.as_ref()).await?;
        let release_correlation_id = match &*state.phase() {
            Phase::Releasing(request_id) => Some(request_id.clone()),
            Phase::Active | Phase::Terminal => None,
        };
        let event = decode_event(&state, &text, next_sequence, release_correlation_id.as_deref())?;
        next_sequence = next_sequence.checked_add(1).ok_or_else(|| {
            TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The Session hold event sequence overflowed.",
            )
        })?;
        let released = matches!(event, SessionHoldEvent::Released { .. });
        // A reader that went away does not end the lease; `release` does.
        state.events.send(event);
        if released {
            return Ok(());
        }
    }
}

async fn open(
    endpoint: &DaemonEndpoint,
    device_id: &str,
    client_kind: ClientKind,
    client_instance_id: &str,
    factory: &dyn ChannelSocketFactory,
    request_id: &str,
) -> TrailClientResult<SessionHold> {
    let socket = factory.connect(endpoint).await?;
    let acquire = SessionHoldAcquire {
        r#type: "session.acquire".to_owned(),
        request_id: request_id.to_owned(),
        device_id: device_id.to_owned(),
        client_kind,
        client_instance_id: client_instance_id.to_owned(),
    };
    let acquired = async {
        socket.send(encode(&acquire, "The Session acquire message could not be encoded.")?).await?;
        let first = receive_text(socket.as_ref()).await?;
        decode_first(&first, endpoint, request_id)
    }
    .await;
    let (correlation_id, session) = match acquired {
        Ok(acquired) => acquired,
        Err(error) => {
            socket.close().await;
            return Err(error);
        }
    };
    let (events_sender, events) = channel_events(Buffering::Newest(64));
    events_sender.send(SessionHoldEvent::Acquired {
        sequence: 1,
        correlation_id,
        session: Box::new(session.clone()),
    });
    let state = Arc::new(HoldState {
        socket,
        protocol_version: endpoint.protocol_version,
        device_id: session.device_id.clone(),
        session_id: session.session_id.clone(),
        events: events_sender,
        phase: Mutex::new(Phase::Active),
        outcome: watch::Sender::new(None),
    });
    let receiving = state.clone();
    tokio::spawn(async move {
        // Success means the released event arrived.
        let result = receive_events(receiving.clone()).await;
        finish(receiving, result).await;
    });
    Ok(SessionHold { acquired_session: session, events, releaser: SessionHoldReleaser(state) })
}

impl TrailClient {
    /// Acquires the Session of `device_id` and keeps its lease until released.
    pub async fn open_session_hold(&self, device_id: &str) -> TrailClientResult<SessionHold> {
        require_channel_identity(&self.client_instance_id, device_id)?;
        let factory = system_factory();
        let factory = &factory;
        self.with_ensured_endpoint(|endpoint| async move {
            open(
                &endpoint,
                device_id,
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

/// Opens a hold over a test's socket.
#[cfg(test)]
pub(super) async fn open_with(
    endpoint: &DaemonEndpoint,
    device_id: &str,
    factory: &dyn ChannelSocketFactory,
    request_id: &str,
) -> TrailClientResult<SessionHold> {
    open(endpoint, device_id, ClientKind::Cli, "cli-hold-test", factory, request_id).await
}
