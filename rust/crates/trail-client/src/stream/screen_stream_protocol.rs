//! Opening a screen stream: the handshake, and the decoding of the text events by phase.

use std::sync::Arc;

use serde::Deserialize;
use serde::de::DeserializeOwned;
use trail_api::ClientKind;
use trail_base::SharedClock;

use super::screen_stream::{ScreenStream, ScreenStreamOpened};
use super::screen_stream_connection_state::ScreenStreamConnectionState;
use super::screen_stream_mapping as mapping;
use super::screen_stream_socket::{ScreenStreamSocket, ScreenStreamSocketFactory, ScreenStreamSocketMessage};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

const MAXIMUM_DISCRIMINATOR_BYTES: usize = 64;

pub struct ScreenStreamProtocol;

pub(super) struct Connected {
    pub socket: Arc<dyn ScreenStreamSocket>,
    pub opened: ScreenStreamOpened,
}

/// Who opens a stream, and on what: what every (re)connection sends.
#[derive(Clone)]
pub(super) struct OpenRequest {
    pub endpoint: DaemonEndpoint,
    pub device_id: String,
    pub client_kind: ClientKind,
    pub client_instance_id: String,
    /// A watch-only stream ends with the Session it shows: it never reconnects, its viewer opens
    /// a new one.
    pub watch: bool,
}

pub(super) enum ScreenStreamWireEvent {
    Opened(trail_api::ScreenStreamOpenedEvent),
    KeyframeRequested(trail_api::ScreenStreamKeyframeRequestedEvent),
    Pong(trail_api::ScreenStreamPongEvent),
    PointerAccepted(trail_api::ScreenStreamPointerAcceptedEvent),
    PointerRejected(trail_api::ScreenStreamPointerRejectedEvent),
    CommandAccepted(trail_api::ScreenStreamCommandAcceptedEvent),
    CommandRejected(trail_api::ScreenStreamCommandRejectedEvent),
    Statistics(Box<trail_api::ScreenStreamStatisticsEvent>),
    Touch(trail_api::ScreenStreamTouchEvent),
    Closed(trail_api::ScreenStreamClosedEvent),
    PreOpenError(trail_api::ScreenStreamPreOpenErrorEvent),
    ActiveError(trail_api::ScreenStreamActiveErrorEvent),
}

impl ScreenStreamWireEvent {
    pub fn sequence(&self) -> u64 {
        match self {
            Self::Opened(event) => event.sequence,
            Self::KeyframeRequested(event) => event.sequence,
            Self::Pong(event) => event.sequence,
            Self::PointerAccepted(event) => event.sequence,
            Self::PointerRejected(event) => event.sequence,
            Self::CommandAccepted(event) => event.sequence,
            Self::CommandRejected(event) => event.sequence,
            Self::Statistics(event) => event.sequence,
            Self::Touch(event) => event.sequence,
            Self::Closed(event) => event.sequence,
            Self::PreOpenError(event) => event.sequence,
            Self::ActiveError(event) => event.sequence,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DecodePhase {
    PreOpen,
    Active,
}

#[derive(Deserialize)]
struct EventDiscriminator {
    r#type: String,
}

impl ScreenStreamProtocol {
    pub const RECONNECT_WINDOW_NANOSECONDS: u64 = 3_000_000_000;
    pub const RECONNECT_DELAYS_NANOSECONDS: [u64; 4] = [0, 100_000_000, 300_000_000, 800_000_000];
    pub const MAXIMUM_TEXT_FRAME_BYTES: usize = 1_048_576;

    /// Opens a stream of `device_id` on the daemon of `endpoint`, through sockets of
    /// `socket_factory`, timing reconnects on `clock`.
    pub async fn open(
        endpoint: DaemonEndpoint,
        device_id: String,
        client_kind: ClientKind,
        client_instance_id: String,
        watch: bool,
        socket_factory: Arc<dyn ScreenStreamSocketFactory>,
        clock: SharedClock,
    ) -> TrailClientResult<ScreenStream> {
        let mut request = OpenRequest { endpoint, device_id, client_kind, client_instance_id, watch };
        let connected =
            Self::connect(&request, false, Self::RECONNECT_WINDOW_NANOSECONDS, socket_factory.as_ref()).await?;
        // A human device selector resolves once; reconnects name the device it resolved to.
        request.device_id.clone_from(&connected.opened.device_id);
        let opened = connected.opened.clone();
        let state = ScreenStreamConnectionState::new(request, socket_factory, clock, connected);
        Ok(ScreenStream::new(opened, state))
    }

    pub(super) async fn connect(
        request: &OpenRequest,
        reconnected: bool,
        timeout_nanoseconds: u64,
        socket_factory: &dyn ScreenStreamSocketFactory,
    ) -> TrailClientResult<Connected> {
        let socket = socket_factory.connect(&request.endpoint, timeout_nanoseconds).await?;
        match Self::handshake(socket.as_ref(), request, reconnected).await {
            Ok(opened) => Ok(Connected { socket, opened }),
            Err(error) => {
                socket.close().await;
                Err(error)
            }
        }
    }

    async fn handshake(
        socket: &dyn ScreenStreamSocket,
        request: &OpenRequest,
        reconnected: bool,
    ) -> TrailClientResult<ScreenStreamOpened> {
        let request_id = mapping::make_request_id();
        // A reconnection never watches: a watch-only stream does not reconnect.
        let watch = request.watch && !reconnected;
        let open = mapping::wire_screen_stream_open(&request_id, request, watch)?;
        socket.send(Self::encode(&open)?).await?;
        let ScreenStreamSocketMessage::Text(text) = socket.receive().await? else {
            return Err(Self::protocol_error("first_frame_type"));
        };
        let version = request.endpoint.protocol_version;
        match Self::decode_event(&text, DecodePhase::PreOpen)? {
            ScreenStreamWireEvent::Opened(source) => {
                mapping::screen_stream_opened(source, version, &request_id, reconnected)
            }
            ScreenStreamWireEvent::PreOpenError(source) => {
                Err(mapping::screen_stream_pre_open_error(source, version, &request_id)?)
            }
            ScreenStreamWireEvent::ActiveError(source) => {
                Err(mapping::screen_stream_admission_error(source, version, &request_id)?)
            }
            _ => Err(Self::protocol_error("first_event")),
        }
    }

    pub(super) fn decode_active_event(text: &str) -> TrailClientResult<ScreenStreamWireEvent> {
        Self::decode_event(text, DecodePhase::Active)
    }

    fn decode_event(text: &str, phase: DecodePhase) -> TrailClientResult<ScreenStreamWireEvent> {
        use ScreenStreamWireEvent as Event;

        if text.len() > Self::MAXIMUM_TEXT_FRAME_BYTES {
            return Err(Self::protocol_error("frame_size"));
        }
        let discriminator: EventDiscriminator =
            serde_json::from_str(text).map_err(|_| Self::protocol_error("event_discriminator"))?;
        let kind = discriminator.r#type.as_str();
        if kind.is_empty() || kind.len() > MAXIMUM_DISCRIMINATOR_BYTES {
            return Err(Self::protocol_error("event_type"));
        }
        fn decoded<T: DeserializeOwned>(text: &str) -> TrailClientResult<T> {
            serde_json::from_str(text).map_err(|_| ScreenStreamProtocol::protocol_error("event"))
        }
        Ok(match (phase, kind) {
            (DecodePhase::PreOpen, "stream.opened") => Event::Opened(decoded(text)?),
            (DecodePhase::PreOpen, "stream.error") => match serde_json::from_str(text) {
                Ok(pre_open) => Event::PreOpenError(pre_open),
                // Not the shape without identity: an admitted stream's error, or neither.
                Err(_) => Event::ActiveError(decoded(text)?),
            },
            (DecodePhase::Active, "stream.keyframeRequested") => Event::KeyframeRequested(decoded(text)?),
            (DecodePhase::Active, "stream.pong") => Event::Pong(decoded(text)?),
            (DecodePhase::Active, "stream.pointerAccepted") => Event::PointerAccepted(decoded(text)?),
            (DecodePhase::Active, "stream.pointerRejected") => Event::PointerRejected(decoded(text)?),
            (DecodePhase::Active, "stream.commandAccepted") => Event::CommandAccepted(decoded(text)?),
            (DecodePhase::Active, "stream.commandRejected") => Event::CommandRejected(decoded(text)?),
            (DecodePhase::Active, "stream.statistics") => Event::Statistics(decoded(text)?),
            (DecodePhase::Active, "stream.touch") => Event::Touch(decoded(text)?),
            (DecodePhase::Active, "stream.closed") => Event::Closed(decoded(text)?),
            // A pre-open error is missing the fenced identity and therefore cannot decode as
            // this exact active shape.
            (DecodePhase::Active, "stream.error") => Event::ActiveError(decoded(text)?),
            _ => return Err(Self::protocol_error("event_phase_or_type")),
        })
    }

    pub(super) fn can_reconnect(error: &TrailClientError) -> bool {
        error.retryable
            && matches!(
                error.code,
                TrailClientErrorCode::DaemonUnavailable
                    | TrailClientErrorCode::HostTransportUnavailable
                    | TrailClientErrorCode::Timeout
            )
    }

    pub(super) fn protocol_error(field: &str) -> TrailClientError {
        TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The daemon sent an invalid screen stream event.",
        )
        .detail("field", field)
    }

    pub(super) fn encode<T: serde::Serialize>(value: &T) -> TrailClientResult<String> {
        serde_json::to_string(value).map_err(|_| {
            TrailClientError::new(TrailClientErrorCode::Internal, "The screen stream request could not be encoded.")
        })
    }
}
