//! What a screen stream connection (`/v0/screen-streams`) sends, how it closes, which protocol it
//! speaks, and the protocol itself apart from the socket that carries it.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::sync::oneshot;
use trail_api::{self as api, ProtocolVersion};
use trail_base::{EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_daemon_services::{
    ScreenStreamController, ScreenStreamInteractiveCommand, ScreenStreamRelease, SessionHoldReleaseReason,
};
use trail_device::{DeviceFoldDrive, DeviceSelectionScope};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, ScreenTouchEvent,
    ScreenTouchKind, ScreenVideoDriver, SessionOwnerRequest,
};
use trail_stream::{
    ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamDurationHistogram, ScreenStreamEvent, ScreenStreamStatistics,
    ScreenStreamTerminal, ScreenStreamTerminalDisposition, ScreenStreamTransportStatistics,
};

use super::inbound_json::decode_inbound;
use super::{
    DaemonWireProtocol, ScreenStreamWireCodec, ScreenStreamWireCodecError, ScreenStreamWireSegments, wire_json,
};
use crate::locking::locked;
use crate::transport::{DaemonScreenStreamDurationHistogramSnapshot, DaemonScreenStreamTransportStatisticsSnapshot};

/// One message for the connection's writer.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum DaemonScreenStreamOutbound {
    Text {
        text: String,
        terminal: bool,
    },
    Binary(ScreenStreamWireSegments),
    /// The configuration and the first keyframe: one admission to the writer's bounded mailbox,
    /// still two separate binary messages on the wire.
    BinarySynchronizationPoint {
        configuration: ScreenStreamWireSegments,
        keyframe: ScreenStreamWireSegments,
    },
}

impl DaemonScreenStreamOutbound {
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::Text { terminal: true, .. })
    }
}

/// How the connection closes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonScreenStreamCloseDisposition {
    Normal,
    GoingAway,
    ProtocolError,
    PolicyViolation,
    MessageTooLarge,
    UnexpectedServerError,
}

pub struct DaemonScreenStreamWireProtocol;

impl DaemonScreenStreamWireProtocol {
    pub fn validate(selected: ProtocolVersion) -> TrailResult<()> {
        DaemonWireProtocol::require_spoken(selected, "Screen streaming")
    }
}

/// What the connection's writer holds and has written, sampled for `stream.statistics`.
pub type DaemonScreenStreamTransportStatisticsProvider =
    Arc<dyn Fn() -> DaemonScreenStreamTransportStatisticsSnapshot + Send + Sync>;

/// Why [`DaemonScreenStreamWireSession::next_media`] has nothing more to give.
#[derive(Debug, Clone, PartialEq)]
pub enum DaemonScreenStreamMediaError {
    /// The Runtime ended the stream; [`DaemonScreenStreamWireSession::media_failed`] tells the
    /// client.
    Terminal(ScreenStreamTerminal),
    /// A chunk could not be put in a frame.
    Codec(ScreenStreamWireCodecError),
    /// An event could not be made.
    Trail(TrailError),
}

impl DaemonScreenStreamMediaError {
    /// The error's type, as logs name it.
    pub fn type_name(&self) -> &'static str {
        match self {
            Self::Terminal(_) => "ScreenStreamTerminal",
            Self::Codec(_) => "ScreenStreamWireCodecError",
            Self::Trail(_) => "TrailError",
        }
    }
}

impl From<TrailError> for DaemonScreenStreamMediaError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl From<ScreenStreamWireCodecError> for DaemonScreenStreamMediaError {
    fn from(error: ScreenStreamWireCodecError) -> Self {
        Self::Codec(error)
    }
}

/// What a message failed on.
#[derive(Debug, Clone)]
enum StreamError {
    Trail(TrailError),
    /// The text is not the JSON of the message it says it is.
    Decoding,
}

impl StreamError {
    fn type_name(&self) -> &'static str {
        match self {
            Self::Trail(_) => "TrailError",
            Self::Decoding => "DecodingError",
        }
    }
}

impl From<TrailError> for StreamError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

/// The settings of one connection's stream.
pub struct DaemonScreenStreamWireSessionOptions {
    pub application: Arc<DaemonApplication>,
    pub connection_id: String,
    pub selected_version: ProtocolVersion,
    /// `X-Trail-Client-Name` of the upgrade; the stream's owner carries it.
    pub client_name: Option<String>,
    /// Whether the connection came through the remote listener, which names the client itself.
    pub through_remote: bool,
    pub maximum_message_bytes: usize,
    pub logger: Logger,
    pub clock: SharedClock,
    pub transport_statistics: DaemonScreenStreamTransportStatisticsProvider,
}

impl DaemonScreenStreamWireSessionOptions {
    /// A loopback connection's settings: no client name, a 1 MiB message limit, the application's
    /// stream clock and a writer that has written nothing.
    pub fn new(
        application: Arc<DaemonApplication>,
        connection_id: impl Into<String>,
        selected_version: ProtocolVersion,
    ) -> Self {
        let clock = application.stream_clock().clone();
        Self {
            application,
            connection_id: connection_id.into(),
            selected_version,
            client_name: None,
            through_remote: false,
            maximum_message_bytes: 1_048_576,
            logger: Logger::new(Area::Daemon, "screen-stream"),
            clock,
            transport_statistics: Arc::new(DaemonScreenStreamTransportStatisticsSnapshot::empty),
        }
    }
}

/// The only shape read before a message's own: its `type`. The message is then read again as the
/// contract type its `type` names, which refuses any other field.
#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

#[derive(Clone)]
enum Phase {
    AwaitingOpen,
    OpeningPreIdentity,
    OpeningIdentified(Arc<ScreenStreamController>),
    Streaming(Arc<ScreenStreamController>),
    Closing,
    Terminal,
}

struct StreamState {
    phase: Phase,
    sequence: u64,
    last_correlation_id: String,
    open_waiters: Vec<oneshot::Sender<Option<Arc<ScreenStreamController>>>>,
    opened_event_enqueued: bool,
    media_gate_waiters: Vec<oneshot::Sender<bool>>,
    terminal_disposition: Option<DaemonScreenStreamCloseDisposition>,
}

impl StreamState {
    fn next_sequence(&mut self) -> TrailResult<u64> {
        match self.sequence.checked_add(1) {
            Some(next) if next > 0 => {
                self.sequence = next;
                Ok(next)
            }
            _ => Err(TrailError::new(TrailErrorCode::Internal, "The screen stream textual sequence was exhausted.")),
        }
    }

    fn resume_open_waiters(&mut self, controller: Option<&Arc<ScreenStreamController>>) {
        for waiter in self.open_waiters.drain(..) {
            // A waiter that went away needs no answer.
            let _ = waiter.send(controller.cloned());
        }
    }

    fn resume_media_gate(&mut self, value: bool) {
        for waiter in self.media_gate_waiters.drain(..) {
            // A waiter that went away needs no answer.
            let _ = waiter.send(value);
        }
    }

    fn is_streaming(&self, controller: &Arc<ScreenStreamController>) -> bool {
        matches!(&self.phase, Phase::Streaming(current) if Arc::ptr_eq(current, controller))
    }
}

/// A message's synchronous part, done; or the part left that waits on the Runtime.
enum Admitted {
    Done(Option<DaemonScreenStreamOutbound>),
    Open(api::ScreenStreamOpen),
    Ping {
        request: api::ScreenStreamPing,
        controller: Arc<ScreenStreamController>,
    },
    Pointer {
        request: api::ScreenStreamPointer,
        event: InteractivePointerEvent,
        rejected_phase: InteractivePointerPhase,
        controller: Arc<ScreenStreamController>,
    },
    Command {
        request: api::ScreenStreamCommand,
        command: ScreenStreamInteractiveCommand,
        controller: Arc<ScreenStreamController>,
    },
    Close {
        request: api::ScreenStreamClose,
        controller: Arc<ScreenStreamController>,
    },
    /// The stream ends with this error once the controller is closed.
    CloseAndFail {
        controller: Arc<ScreenStreamController>,
        error: StreamError,
        disposition: DaemonScreenStreamCloseDisposition,
    },
}

/// The transport-neutral state machine of `/v0/screen-streams`.
///
/// One task feeds it the client's messages in order ([`receive_text`](Self::receive_text)); others
/// read the media ([`next_media`](Self::next_media)) and the touches; the transport may end it at
/// any time ([`disconnect`](Self::disconnect), [`cancel`](Self::cancel),
/// [`controls_overloaded`](Self::controls_overloaded)). Whatever arrives while an open or a close
/// waits on the Runtime finds the phase that wait left, and the wait checks the phase again when it
/// returns.
pub struct DaemonScreenStreamWireSession {
    application: Arc<DaemonApplication>,
    connection_id: String,
    selected_version: ProtocolVersion,
    client_name: Option<String>,
    through_remote: bool,
    maximum_message_bytes: usize,
    logger: Logger,
    clock: SharedClock,
    transport_statistics: DaemonScreenStreamTransportStatisticsProvider,
    state: Mutex<StreamState>,
}

impl DaemonScreenStreamWireSession {
    pub fn new(options: DaemonScreenStreamWireSessionOptions) -> TrailResult<Self> {
        if options.connection_id.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The screen stream WebSocket connection ID must not be empty.",
            ));
        }
        if options.maximum_message_bytes == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The WebSocket message limit must be positive.",
            ));
        }
        DaemonScreenStreamWireProtocol::validate(options.selected_version)?;
        let state = StreamState {
            phase: Phase::AwaitingOpen,
            sequence: 0,
            last_correlation_id: options.connection_id.clone(),
            open_waiters: Vec::new(),
            opened_event_enqueued: false,
            media_gate_waiters: Vec::new(),
            terminal_disposition: None,
        };
        Ok(Self {
            application: options.application,
            connection_id: options.connection_id,
            selected_version: options.selected_version,
            client_name: options.client_name,
            through_remote: options.through_remote,
            maximum_message_bytes: options.maximum_message_bytes,
            logger: options.logger,
            clock: options.clock,
            transport_statistics: options.transport_statistics,
            state: Mutex::new(state),
        })
    }

    fn state(&self) -> MutexGuard<'_, StreamState> {
        locked(&self.state)
    }

    /// Answers one text message from the client; `None` when there is nothing to say.
    pub async fn receive_text(&self, text: &str) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        // t1 is sampled at control admission, before decoding or any Runtime round trip.
        let received_at_monotonic_nanoseconds = self.clock.now();
        let admitted = {
            let mut state = self.state();
            if text.len() > self.maximum_message_bytes {
                let error =
                    TrailError::new(TrailErrorCode::InvalidArgument, "The WebSocket message exceeds the allowed size.")
                        .detail("field", "frame_size");
                self.fail_locked(
                    &mut state,
                    StreamError::Trail(error),
                    DaemonScreenStreamCloseDisposition::MessageTooLarge,
                )?
            } else {
                match self.admit(&mut state, text) {
                    Ok(admitted) => admitted,
                    Err(error) => {
                        let disposition = close_disposition_for_error(&error);
                        self.fail_locked(&mut state, error, disposition)?
                    }
                }
            }
        };
        match admitted {
            Admitted::Done(response) => Ok(response),
            Admitted::Open(request) => self.open(request).await,
            Admitted::Ping { request, controller } => {
                match self.ping(&request, &controller, received_at_monotonic_nanoseconds).await {
                    Ok(response) => Ok(Some(response)),
                    Err(error) => {
                        let disposition = close_disposition_for_error(&error);
                        self.fail(error, disposition).await
                    }
                }
            }
            Admitted::Pointer { request, event, rejected_phase, controller } => {
                let performed = controller.perform_interactive_pointer(event.clone()).await;
                let response = {
                    let mut state = self.state();
                    // An acceptance that cannot be made is answered as a rejection.
                    match performed.and_then(|()| {
                        self.pointer_accepted_event(&mut state, &request.request_id, &controller, &event)
                    }) {
                        Ok(accepted) => Ok(accepted),
                        Err(error) => {
                            self.pointer_rejected_event(&mut state, &error, &request, &controller, rejected_phase)
                        }
                    }
                };
                self.respond(response).await
            }
            Admitted::Command { request, command, controller } => {
                let performed = controller.perform_interactive_command(command).await;
                let response = {
                    let mut state = self.state();
                    // An acceptance that cannot be made is answered as a rejection.
                    match performed.and_then(|()| {
                        self.command_accepted_event(&mut state, &request.request_id, &controller, request.command)
                    }) {
                        Ok(accepted) => Ok(accepted),
                        Err(error) => self.command_rejected_event(
                            &mut state,
                            &error,
                            &request.request_id,
                            &controller,
                            request.command,
                        ),
                    }
                };
                self.respond(response).await
            }
            Admitted::Close { request, controller } => {
                let release = controller.close(SessionHoldReleaseReason::ClientRequest).await;
                let response = {
                    let mut state = self.state();
                    state.phase = Phase::Terminal;
                    state.terminal_disposition = Some(DaemonScreenStreamCloseDisposition::Normal);
                    state.resume_media_gate(false);
                    self.closed_event(&mut state, &request.request_id, &release)
                };
                self.respond(response).await
            }
            Admitted::CloseAndFail { controller, error, disposition } => {
                self.close_and_fail(controller, error, disposition).await
            }
        }
    }

    /// An event made after a Runtime call; one that cannot be made ends the stream.
    async fn respond(
        &self,
        response: TrailResult<DaemonScreenStreamOutbound>,
    ) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        match response {
            Ok(response) => Ok(Some(response)),
            Err(error) => {
                let error = StreamError::Trail(error);
                let disposition = close_disposition_for_error(&error);
                self.fail(error, disposition).await
            }
        }
    }

    /// Binary messages from the client end the stream.
    pub async fn receive_binary(&self) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let error = TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Binary client messages are not supported on a screen stream.",
        )
        .detail("field", "frame_type");
        self.fail(StreamError::Trail(error), DaemonScreenStreamCloseDisposition::ProtocolError).await
    }

    /// The stream once it opens; `None` for a stream that never will.
    pub async fn await_opened_controller(&self) -> Option<Arc<ScreenStreamController>> {
        let waiting = {
            let mut state = self.state();
            match &state.phase {
                Phase::Streaming(controller) => return Some(controller.clone()),
                Phase::Closing | Phase::Terminal => return None,
                Phase::AwaitingOpen | Phase::OpeningPreIdentity | Phase::OpeningIdentified(_) => {
                    let (sender, receiver) = oneshot::channel();
                    state.open_waiters.push(sender);
                    receiver
                }
            }
        };
        waiting.await.unwrap_or(None)
    }

    /// The next binary message or `stream.statistics`, once `stream.opened` is on its way; `None`
    /// once the stream has nothing more to show.
    pub async fn next_media(&self) -> Result<Option<DaemonScreenStreamOutbound>, DaemonScreenStreamMediaError> {
        let Some(controller) = self.await_opened_controller().await else { return Ok(None) };
        if !self.wait_until_opened_event_enqueued().await {
            return Ok(None);
        }
        let Some(event) = controller.next().await.map_err(DaemonScreenStreamMediaError::Terminal)? else {
            return Ok(self.terminate_stream(None, None).await?);
        };
        match event {
            ScreenStreamEvent::Chunk(chunk) => {
                if chunk.kind == ScreenStreamChunkKind::Configuration {
                    let paired = controller.next().await.map_err(DaemonScreenStreamMediaError::Terminal)?;
                    let keyframe = match paired {
                        Some(ScreenStreamEvent::Chunk(keyframe))
                            if keyframe.kind == ScreenStreamChunkKind::Keyframe
                                && chunk.sequence < u64::MAX
                                && keyframe.sequence == chunk.sequence + 1
                                && keyframe.epoch == chunk.epoch
                                && keyframe.codec == chunk.codec
                                && keyframe.format == chunk.format
                                && keyframe.captured_at_monotonic_nanoseconds
                                    == chunk.captured_at_monotonic_nanoseconds
                                && keyframe.geometry == chunk.geometry =>
                        {
                            keyframe
                        }
                        _ => {
                            return Err(DaemonScreenStreamMediaError::Terminal(
                                ScreenStreamTerminal::producer_failure(TrailError::new(
                                    TrailErrorCode::Internal,
                                    "The Runtime emitted a decoder configuration without its paired IDR.",
                                )),
                            ));
                        }
                    };
                    return Ok(Some(DaemonScreenStreamOutbound::BinarySynchronizationPoint {
                        configuration: ScreenStreamWireCodec::encode_segments(&chunk, false, true)?,
                        keyframe: ScreenStreamWireCodec::encode_segments(&keyframe, false, true)?,
                    }));
                }
                Ok(Some(DaemonScreenStreamOutbound::Binary(ScreenStreamWireCodec::encode_segments(
                    &chunk, false, true,
                )?)))
            }
            ScreenStreamEvent::Companion(chunk) => Ok(Some(DaemonScreenStreamOutbound::Binary(
                ScreenStreamWireCodec::encode_segments(&chunk, true, false)?,
            ))),
            ScreenStreamEvent::Statistics(statistics) => {
                let transport = (self.transport_statistics)();
                let mut state = self.state();
                if !state.is_streaming(&controller) {
                    return Ok(None);
                }
                let correlation_id = state.last_correlation_id.clone();
                Ok(Some(self.statistics_event(&mut state, &correlation_id, &controller, &statistics, &transport)?))
            }
        }
    }

    /// The opened stream's touches (`stream.touch`), once its `stream.opened` is on the wire;
    /// `None` for a stream that never opened.
    pub async fn touches(&self) -> Option<EventStream<ScreenTouchEvent>> {
        let controller = self.await_opened_controller().await?;
        if !self.wait_until_opened_event_enqueued().await {
            return None;
        }
        controller.take_touches()
    }

    /// One touch as `stream.touch`, or `None` once the stream stopped streaming.
    pub fn touch_message(&self, touch: &ScreenTouchEvent) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let mut state = self.state();
        let Phase::Streaming(controller) = state.phase.clone() else { return Ok(None) };
        require_identity(&controller)?;
        let wire_touch = wire_touch(touch);
        // The sequence goes back when encoding fails: a hole would hold every later text event in
        // the ordered writer.
        let event_sequence = state.next_sequence()?;
        let event = api::ScreenStreamTouchEvent {
            version: self.protocol_version(),
            sequence: event_sequence,
            r#type: "stream.touch".to_owned(),
            correlation_id: state.last_correlation_id.clone(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            touch_id: wire_touch.touch_id,
            kind: wire_touch.kind,
            driver: wire_touch.driver,
            points: wire_touch.points,
            duration_ms: wire_touch.duration_ms,
            contacts: wire_touch.contacts,
            author: wire_touch.author,
        };
        match encode(&event, false) {
            Ok(message) => Ok(Some(message)),
            Err(error) => {
                state.sequence = event_sequence - 1;
                Err(error)
            }
        }
    }

    /// `path` cut to what `stream.touch` carries (one to three points): the first, the middle and
    /// the last.
    pub fn wire_path<T: Clone>(path: &[T]) -> Vec<T> {
        if path.len() <= 3 {
            return path.to_vec();
        }
        vec![path[0].clone(), path[path.len() / 2].clone(), path[path.len() - 1].clone()]
    }

    /// The Runtime ended the stream. Its terminal says how; that is never read back from an error
    /// code here.
    pub async fn media_failed(
        &self,
        terminal: &ScreenStreamTerminal,
    ) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let disposition = match terminal.disposition {
            ScreenStreamTerminalDisposition::ProducerFailure => {
                DaemonScreenStreamCloseDisposition::UnexpectedServerError
            }
            ScreenStreamTerminalDisposition::SubscriberFailure => DaemonScreenStreamCloseDisposition::PolicyViolation,
        };
        self.terminate_stream(Some(&terminal.error), Some(disposition)).await
    }

    /// Opens the media gate, only once the one outbound path took `stream.opened`.
    pub fn mark_opened_event_enqueued(&self) {
        let mut state = self.state();
        if !matches!(state.phase, Phase::Streaming(_)) || state.opened_event_enqueued {
            return;
        }
        state.opened_event_enqueued = true;
        state.resume_media_gate(true);
    }

    pub fn close_disposition(&self) -> DaemonScreenStreamCloseDisposition {
        self.state().terminal_disposition.unwrap_or(DaemonScreenStreamCloseDisposition::Normal)
    }

    /// Fails a client that sends controls faster than they can be answered. Once the Runtime handed
    /// a controller over, the error carries its identity even while the readiness ping still
    /// waits.
    pub async fn controls_overloaded(&self) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let error = TrailError::new(TrailErrorCode::InvalidArgument, "Too many screen stream controls are pending.")
            .retryable(false)
            .detail("field", "control_rate");
        let controller = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::OpeningPreIdentity => {
                    state.phase = Phase::Terminal;
                    state.terminal_disposition = Some(DaemonScreenStreamCloseDisposition::PolicyViolation);
                    None
                }
                Phase::OpeningIdentified(controller) | Phase::Streaming(controller) => {
                    state.phase = Phase::Closing;
                    Some(controller)
                }
                Phase::AwaitingOpen => {
                    let failed = self.fail_locked(
                        &mut state,
                        StreamError::Trail(error),
                        DaemonScreenStreamCloseDisposition::PolicyViolation,
                    )?;
                    return match failed {
                        Admitted::Done(response) => Ok(response),
                        _ => Ok(None),
                    };
                }
                Phase::Closing | Phase::Terminal => return Ok(None),
            }
        };
        match controller {
            None => {
                // Whether an open was still pending changes nothing here.
                let _ = self.application.terminate_pending_screen_stream_open(&self.connection_id);
                let mut state = self.state();
                state.resume_open_waiters(None);
                state.resume_media_gate(false);
                let correlation_id = state.last_correlation_id.clone();
                self.pre_open_error_event(&mut state, &StreamError::Trail(error), &correlation_id).map(Some)
            }
            Some(controller) => {
                let release = controller.close(SessionHoldReleaseReason::Invalidated).await;
                let mut state = self.state();
                state.phase = Phase::Terminal;
                state.terminal_disposition = Some(DaemonScreenStreamCloseDisposition::PolicyViolation);
                state.resume_open_waiters(None);
                state.resume_media_gate(false);
                let correlation_id = state.last_correlation_id.clone();
                self.active_error_event(&mut state, &StreamError::Trail(error), &correlation_id, &release).map(Some)
            }
        }
    }

    /// The client went away.
    pub async fn disconnect(&self) -> Option<ScreenStreamRelease> {
        self.close_for_transport(SessionHoldReleaseReason::Disconnected).await
    }

    /// The daemon ended the connection.
    pub async fn cancel(&self) -> Option<ScreenStreamRelease> {
        self.close_for_transport(SessionHoldReleaseReason::Cancelled).await
    }

    /// A message's part that needs no Runtime call, done under the state's lock so nothing comes
    /// between the phase it reads and the phase it leaves.
    fn admit(&self, state: &mut StreamState, text: &str) -> Result<Admitted, StreamError> {
        let discriminator: Discriminator = decode(text)?;
        require_bounded_nonempty(&discriminator.r#type, "type", 64)?;
        match state.phase.clone() {
            Phase::AwaitingOpen => {
                if discriminator.r#type != "stream.open" {
                    return Err(invalid_message("first_message").into());
                }
                let request: api::ScreenStreamOpen = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                require_bounded_nonempty(&request.device_id, "deviceId", 512)?;
                require_bounded_nonempty(&request.client_instance_id, "clientInstanceId", 256)?;
                state.phase = Phase::OpeningPreIdentity;
                state.last_correlation_id.clone_from(&request.request_id);
                Ok(Admitted::Open(request))
            }
            Phase::Streaming(controller) => self.admit_control(state, &discriminator.r#type, text, controller),
            Phase::OpeningPreIdentity | Phase::OpeningIdentified(_) | Phase::Closing | Phase::Terminal => {
                Err(invalid_message("connection_state").into())
            }
        }
    }

    fn admit_control(
        &self,
        state: &mut StreamState,
        message_type: &str,
        text: &str,
        controller: Arc<ScreenStreamController>,
    ) -> Result<Admitted, StreamError> {
        match message_type {
            "stream.requestKeyframe" => {
                let request: api::ScreenStreamRequestKeyframe = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                state.last_correlation_id.clone_from(&request.request_id);
                controller.request_keyframe();
                Ok(Admitted::Done(Some(self.keyframe_requested_event(state, &request.request_id, &controller)?)))
            }
            "stream.setRate" => {
                let request: api::ScreenStreamSetRate = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                let rate = match request.maximum_frames_per_second {
                    None => None,
                    Some(rate) => match u8::try_from(rate) {
                        Ok(rate) if (1..=60).contains(&rate) => Some(rate),
                        _ => return Err(invalid_message("maximumFramesPerSecond").into()),
                    },
                };
                state.last_correlation_id.clone_from(&request.request_id);
                controller.set_rate(rate);
                Ok(Admitted::Done(None))
            }
            "ping" => {
                let request: api::ScreenStreamPing = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                state.last_correlation_id.clone_from(&request.request_id);
                Ok(Admitted::Ping { request, controller })
            }
            "stream.pointer" => {
                let request: api::ScreenStreamPointer = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                require_bounded_nonempty(&request.gesture_id, "gestureId", 256)?;
                state.last_correlation_id.clone_from(&request.request_id);
                // The rejection echoes the frame's phase as a whole (the client compares it with
                // what it sent), so it comes from the wire contacts even when the frame does not
                // decode.
                let rejected_phase =
                    aggregate_pointer_phase(&request.contacts.iter().map(|contact| contact.phase).collect::<Vec<_>>());
                match pointer_event(&request) {
                    Ok(event) => Ok(Admitted::Pointer { request, event, rejected_phase, controller }),
                    Err(error) => Ok(Admitted::Done(Some(self.pointer_rejected_event(
                        state,
                        &error,
                        &request,
                        &controller,
                        rejected_phase,
                    )?))),
                }
            }
            "stream.command" => {
                let request: api::ScreenStreamCommand = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                state.last_correlation_id.clone_from(&request.request_id);
                match interactive_command(&request) {
                    Ok(command) => Ok(Admitted::Command { request, command, controller }),
                    Err(error) => Ok(Admitted::Done(Some(self.command_rejected_event(
                        state,
                        &error,
                        &request.request_id,
                        &controller,
                        request.command,
                    )?))),
                }
            }
            "stream.close" => {
                let request: api::ScreenStreamClose = decode(text)?;
                require_bounded_nonempty(&request.request_id, "requestId", 256)?;
                state.last_correlation_id.clone_from(&request.request_id);
                state.phase = Phase::Closing;
                Ok(Admitted::Close { request, controller })
            }
            _ => Err(invalid_message("message_type").into()),
        }
    }

    async fn open(&self, request: api::ScreenStreamOpen) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let error = match self.open_stream(&request).await {
            Ok(response) => return Ok(response),
            Err(error) => error,
        };
        let failed = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::OpeningIdentified(controller) => {
                    state.phase = Phase::Closing;
                    Err(controller)
                }
                Phase::OpeningPreIdentity => {
                    state.phase = Phase::Terminal;
                    state.terminal_disposition = Some(close_disposition_for_error(&error));
                    state.resume_open_waiters(None);
                    state.resume_media_gate(false);
                    return self.pre_open_error_event(&mut state, &error, &request.request_id).map(Some);
                }
                Phase::Closing | Phase::Terminal => return Ok(None),
                // The opened event could not be made: the stream fails like any other.
                Phase::AwaitingOpen | Phase::Streaming(_) => {
                    let disposition = close_disposition_for_error(&error);
                    Ok(self.fail_locked(&mut state, error.clone(), disposition)?)
                }
            }
        };
        let controller = match failed {
            Ok(Admitted::CloseAndFail { controller, error, disposition }) => {
                return self.close_and_fail(controller, error, disposition).await;
            }
            Ok(Admitted::Done(response)) => return Ok(response),
            Ok(_) => return Ok(None),
            Err(controller) => controller,
        };
        let release = controller.close(SessionHoldReleaseReason::Invalidated).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        state.terminal_disposition = Some(close_disposition_for_reason(release.reason));
        state.resume_open_waiters(None);
        state.resume_media_gate(false);
        self.active_error_event(&mut state, &error, &request.request_id, &release).map(Some)
    }

    /// Opens the stream and proves it with a readiness ping. A failure leaves the phase it found
    /// for [`open`](Self::open) to end.
    async fn open_stream(
        &self,
        request: &api::ScreenStreamOpen,
    ) -> Result<Option<DaemonScreenStreamOutbound>, StreamError> {
        if self.through_remote
            && let Ok(id) = trail_base::DeviceId::parse(&request.device_id)
        {
            id.check_access(true)?;
        }
        let device_id =
            self.application.resolve_device_selector(&request.device_id, DeviceSelectionScope::Started).await?;
        device_id.check_access(self.through_remote)?;
        let watch = request.watch == Some(true);
        let owner = SessionOwnerRequest::new(
            trail_wire::session_client_kind(request.client_kind, self.through_remote)?,
            request.client_instance_id.as_str(),
            if watch { "screen.watch" } else { "screen.stream" },
            request.request_id.as_str(),
            self.client_name.as_deref(),
        )?;
        let opened = self.application.open_screen_stream(&self.connection_id, &device_id, &owner, watch).await?;

        // Identity exists at this exact transition, before the readiness ping can wait.
        let identified = {
            let mut state = self.state();
            if matches!(state.phase, Phase::OpeningPreIdentity) {
                state.phase = Phase::OpeningIdentified(opened.clone());
                true
            } else {
                false
            }
        };
        if !identified {
            opened.close(SessionHoldReleaseReason::Invalidated).await;
            return Ok(None);
        }

        opened.ping().await?;
        let mut state = self.state();
        match &state.phase {
            Phase::OpeningIdentified(current) if Arc::ptr_eq(current, &opened) => {}
            _ => return Ok(None),
        }
        state.phase = Phase::Streaming(opened.clone());
        state.resume_open_waiters(Some(&opened));
        Ok(Some(self.opened_event(&mut state, &request.request_id, &opened)?))
    }

    async fn ping(
        &self,
        request: &api::ScreenStreamPing,
        controller: &Arc<ScreenStreamController>,
        server_received_at_monotonic_nanoseconds: u64,
    ) -> Result<DaemonScreenStreamOutbound, StreamError> {
        controller.ping().await?;
        let mut state = self.state();
        Ok(self.pong_event(
            &mut state,
            &request.request_id,
            controller,
            request.client_sent_at_monotonic_nanoseconds,
            server_received_at_monotonic_nanoseconds,
        )?)
    }

    async fn terminate_stream(
        &self,
        error: Option<&TrailError>,
        disposition: Option<DaemonScreenStreamCloseDisposition>,
    ) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let controller = {
            let mut state = self.state();
            let Phase::Streaming(controller) = state.phase.clone() else { return Ok(None) };
            state.phase = Phase::Closing;
            controller
        };
        let release = controller.close(SessionHoldReleaseReason::Invalidated).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        state.terminal_disposition = Some(
            disposition
                .or_else(|| error.map(|error| close_disposition_for_error(&StreamError::Trail(error.clone()))))
                .unwrap_or_else(|| close_disposition_for_reason(release.reason)),
        );
        state.resume_media_gate(false);
        let correlation_id = state.last_correlation_id.clone();
        match error {
            Some(error) => self
                .active_error_event(&mut state, &StreamError::Trail(error.clone()), &correlation_id, &release)
                .map(Some),
            None => self.closed_event(&mut state, &correlation_id, &release).map(Some),
        }
    }

    async fn fail(
        &self,
        error: StreamError,
        disposition: DaemonScreenStreamCloseDisposition,
    ) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let failed = {
            let mut state = self.state();
            self.fail_locked(&mut state, error, disposition)?
        };
        match failed {
            Admitted::Done(response) => Ok(response),
            Admitted::CloseAndFail { controller, error, disposition } => {
                self.close_and_fail(controller, error, disposition).await
            }
            _ => Ok(None),
        }
    }

    /// The part of a failure that needs no wait: before the stream has a controller it ends here;
    /// with one it is left to close first.
    fn fail_locked(
        &self,
        state: &mut StreamState,
        error: StreamError,
        disposition: DaemonScreenStreamCloseDisposition,
    ) -> TrailResult<Admitted> {
        match state.phase.clone() {
            Phase::OpeningIdentified(controller) | Phase::Streaming(controller) => {
                state.phase = Phase::Closing;
                Ok(Admitted::CloseAndFail { controller, error, disposition })
            }
            Phase::AwaitingOpen | Phase::OpeningPreIdentity => {
                state.phase = Phase::Terminal;
                state.terminal_disposition = Some(disposition);
                state.resume_open_waiters(None);
                state.resume_media_gate(false);
                let correlation_id = state.last_correlation_id.clone();
                Ok(Admitted::Done(Some(self.pre_open_error_event(state, &error, &correlation_id)?)))
            }
            Phase::Closing | Phase::Terminal => Ok(Admitted::Done(None)),
        }
    }

    async fn close_and_fail(
        &self,
        controller: Arc<ScreenStreamController>,
        error: StreamError,
        disposition: DaemonScreenStreamCloseDisposition,
    ) -> TrailResult<Option<DaemonScreenStreamOutbound>> {
        let release = controller.close(SessionHoldReleaseReason::Invalidated).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        state.terminal_disposition = Some(disposition);
        state.resume_open_waiters(None);
        state.resume_media_gate(false);
        let correlation_id = state.last_correlation_id.clone();
        self.active_error_event(&mut state, &error, &correlation_id, &release).map(Some)
    }

    async fn close_for_transport(&self, reason: SessionHoldReleaseReason) -> Option<ScreenStreamRelease> {
        let controller = {
            let mut state = self.state();
            match state.phase.clone() {
                Phase::OpeningIdentified(controller) | Phase::Streaming(controller) => {
                    state.phase = Phase::Closing;
                    controller
                }
                Phase::OpeningPreIdentity => {
                    state.phase = Phase::Terminal;
                    state.terminal_disposition = Some(close_disposition_for_reason(reason));
                    // Whether an open was still pending changes nothing here.
                    let _ = self.application.terminate_pending_screen_stream_open(&self.connection_id);
                    state.resume_open_waiters(None);
                    state.resume_media_gate(false);
                    return None;
                }
                Phase::AwaitingOpen => {
                    state.phase = Phase::Terminal;
                    state.terminal_disposition = Some(close_disposition_for_reason(reason));
                    state.resume_open_waiters(None);
                    state.resume_media_gate(false);
                    return None;
                }
                Phase::Closing | Phase::Terminal => return None,
            }
        };
        let release = controller.close(reason).await;
        let mut state = self.state();
        state.phase = Phase::Terminal;
        state.terminal_disposition = Some(close_disposition_for_reason(release.reason));
        state.resume_open_waiters(None);
        state.resume_media_gate(false);
        Some(release)
    }

    async fn wait_until_opened_event_enqueued(&self) -> bool {
        let waiting = {
            let mut state = self.state();
            if state.opened_event_enqueued {
                return true;
            }
            if !matches!(state.phase, Phase::Streaming(_)) {
                return false;
            }
            let (sender, receiver) = oneshot::channel();
            state.media_gate_waiters.push(sender);
            receiver
        };
        waiting.await.unwrap_or(false)
    }

    fn opened_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let event = api::ScreenStreamOpenedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.opened".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            codec: match controller.codec() {
                ScreenStreamCodec::Hevc => api::ScreenStreamOpenedEventCodec::Hevc,
                ScreenStreamCodec::H264 => api::ScreenStreamOpenedEventCodec::H264,
            },
            format: "avcc".to_owned(),
        };
        encode(&event, false)
    }

    fn keyframe_requested_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let event = api::ScreenStreamKeyframeRequestedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.keyframeRequested".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
        };
        encode(&event, false)
    }

    fn pong_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
        client_sent_at_monotonic_nanoseconds: u64,
        server_received_at_monotonic_nanoseconds: u64,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let event_sequence = state.next_sequence()?;
        // t2 is the last value sampled before the event is encoded and enqueued.
        let server_sent_at_monotonic_nanoseconds = self.clock.now();
        let event = api::ScreenStreamPongEvent {
            version: self.protocol_version(),
            sequence: event_sequence,
            r#type: "stream.pong".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            client_sent_at_monotonic_nanoseconds,
            server_received_at_monotonic_nanoseconds,
            server_sent_at_monotonic_nanoseconds,
        };
        encode(&event, false)
    }

    fn pointer_accepted_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
        event: &InteractivePointerEvent,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let accepted = api::ScreenStreamPointerAcceptedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.pointerAccepted".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            gesture_id: event.gesture_id.clone(),
            gesture_sequence: event.sequence,
            phase: event.phase(),
        };
        encode(&accepted, false)
    }

    fn pointer_rejected_event(
        &self,
        state: &mut StreamState,
        error: &TrailError,
        request: &api::ScreenStreamPointer,
        controller: &ScreenStreamController,
        phase: InteractivePointerPhase,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        self.logger.debug(
            "Interactive pointer phase rejected",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(&request.request_id)),
                ("gesture", LogValue::id(&request.gesture_id)),
                ("phase", LogValue::public(phase.as_str())),
                ("error.code", LogValue::public(error.code)),
            ],
        );
        let rejected = api::ScreenStreamPointerRejectedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.pointerRejected".to_owned(),
            correlation_id: request.request_id.clone(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            gesture_id: request.gesture_id.clone(),
            gesture_sequence: request.gesture_sequence,
            phase,
            error_code: trail_wire::error_code(error.code),
            error_message: error.message.clone(),
            retryable: error.retryable,
            error_details: error_details(error),
        };
        encode(&rejected, false)
    }

    fn command_accepted_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
        command: api::ScreenStreamCommandKind,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let accepted = api::ScreenStreamCommandAcceptedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.commandAccepted".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            command,
        };
        encode(&accepted, false)
    }

    fn command_rejected_event(
        &self,
        state: &mut StreamState,
        error: &TrailError,
        correlation_id: &str,
        controller: &ScreenStreamController,
        command: api::ScreenStreamCommandKind,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        self.logger.debug(
            "Interactive stream command rejected",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(correlation_id)),
                ("command", LogValue::public(command.as_str())),
                ("error.code", LogValue::public(error.code)),
            ],
        );
        let rejected = api::ScreenStreamCommandRejectedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.commandRejected".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            command,
            error_code: trail_wire::error_code(error.code),
            error_message: error.message.clone(),
            retryable: error.retryable,
            error_details: error_details(error),
        };
        encode(&rejected, false)
    }

    fn statistics_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        controller: &ScreenStreamController,
        statistics: &ScreenStreamStatistics,
        transport: &DaemonScreenStreamTransportStatisticsSnapshot,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_identity(controller)?;
        let payload = statistics_payload(statistics, transport)?;
        let event = api::ScreenStreamStatisticsEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.statistics".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: controller.stream_id().to_owned(),
            device_id: controller.identity.device_id.as_str().to_owned(),
            session_id: controller.identity.session_id.clone(),
            generation: controller.identity.generation,
            statistics: payload,
        };
        encode(&event, false)
    }

    fn closed_event(
        &self,
        state: &mut StreamState,
        correlation_id: &str,
        release: &ScreenStreamRelease,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_release_identity(release)?;
        let reason = match release.reason {
            SessionHoldReleaseReason::ClientRequest => api::ScreenStreamClosedEventReason::ClientRequest,
            SessionHoldReleaseReason::Disconnected => api::ScreenStreamClosedEventReason::Disconnected,
            SessionHoldReleaseReason::Cancelled => api::ScreenStreamClosedEventReason::Cancelled,
            SessionHoldReleaseReason::DaemonShutdown => api::ScreenStreamClosedEventReason::DaemonShutdown,
            SessionHoldReleaseReason::Invalidated => api::ScreenStreamClosedEventReason::Invalidated,
        };
        let event = api::ScreenStreamClosedEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.closed".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: release.stream_id.clone(),
            device_id: release.device_id.as_str().to_owned(),
            session_id: release.session_id.clone(),
            generation: release.generation,
            reason,
        };
        encode(&event, true)
    }

    fn pre_open_error_event(
        &self,
        state: &mut StreamState,
        error: &StreamError,
        correlation_id: &str,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        let normalized = self.normalized_and_logged(error, correlation_id);
        let event = api::ScreenStreamPreOpenErrorEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.error".to_owned(),
            correlation_id: correlation_id.to_owned(),
            error_code: trail_wire::error_code(normalized.code),
            error_message: normalized.message.clone(),
            retryable: normalized.retryable,
            error_details: error_details(&normalized),
        };
        encode(&event, true)
    }

    fn active_error_event(
        &self,
        state: &mut StreamState,
        error: &StreamError,
        correlation_id: &str,
        release: &ScreenStreamRelease,
    ) -> TrailResult<DaemonScreenStreamOutbound> {
        require_release_identity(release)?;
        let normalized = self.normalized_and_logged(error, correlation_id);
        let reason = match release.reason {
            SessionHoldReleaseReason::Cancelled | SessionHoldReleaseReason::DaemonShutdown => {
                api::ScreenStreamActiveErrorEventReason::Cancelled
            }
            SessionHoldReleaseReason::ClientRequest
            | SessionHoldReleaseReason::Disconnected
            | SessionHoldReleaseReason::Invalidated => api::ScreenStreamActiveErrorEventReason::Invalidated,
        };
        let event = api::ScreenStreamActiveErrorEvent {
            version: self.protocol_version(),
            sequence: state.next_sequence()?,
            r#type: "stream.error".to_owned(),
            correlation_id: correlation_id.to_owned(),
            stream_id: release.stream_id.clone(),
            device_id: release.device_id.as_str().to_owned(),
            session_id: release.session_id.clone(),
            generation: release.generation,
            reason,
            error_code: trail_wire::error_code(normalized.code),
            error_message: normalized.message.clone(),
            retryable: normalized.retryable,
            error_details: error_details(&normalized),
        };
        encode(&event, true)
    }

    fn protocol_version(&self) -> api::ScreenStreamProtocolVersion {
        api::ScreenStreamProtocolVersion { major: 0, minor: i64::from(self.selected_version.minor) }
    }

    fn normalized_and_logged(&self, error: &StreamError, correlation_id: &str) -> TrailError {
        let normalized = normalize(error);
        self.logger.debug(
            "Screen stream terminated with a protocol error",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(correlation_id)),
                ("error.code", LogValue::public(normalized.code)),
                ("error.type", LogValue::public(error.type_name())),
            ],
        );
        normalized
    }
}

fn decode<T: DeserializeOwned>(text: &str) -> Result<T, StreamError> {
    decode_inbound(text).map_err(|_| StreamError::Decoding)
}

fn encode<T: Serialize>(event: &T, terminal: bool) -> TrailResult<DaemonScreenStreamOutbound> {
    let text = wire_json(event)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The daemon could not encode a screen stream event."))?;
    Ok(DaemonScreenStreamOutbound::Text { text, terminal })
}

fn require_bounded_nonempty(value: &str, field: &str, maximum_bytes: usize) -> TrailResult<()> {
    if value.is_empty() || value.len() > maximum_bytes {
        return Err(invalid_message(field));
    }
    Ok(())
}

fn require_identity(controller: &ScreenStreamController) -> TrailResult<()> {
    if controller.identity.generation == 0 {
        return Err(TrailError::new(TrailErrorCode::Internal, "A screen stream generation must be positive."));
    }
    require_bounded_nonempty(controller.stream_id(), "streamId", 512)?;
    require_bounded_nonempty(controller.identity.device_id.as_str(), "deviceId", 512)?;
    require_bounded_nonempty(&controller.identity.session_id, "sessionId", 512)
}

fn require_release_identity(release: &ScreenStreamRelease) -> TrailResult<()> {
    if release.generation == 0 {
        return Err(TrailError::new(TrailErrorCode::Internal, "A screen stream generation must be positive."));
    }
    require_bounded_nonempty(&release.stream_id, "streamId", 512)?;
    require_bounded_nonempty(release.device_id.as_str(), "deviceId", 512)?;
    require_bounded_nonempty(&release.session_id, "sessionId", 512)
}

fn invalid_message(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The WebSocket message did not match the screen stream protocol.")
        .detail("field", field)
}

fn normalize(error: &StreamError) -> TrailError {
    match error {
        StreamError::Trail(error) => error.clone(),
        StreamError::Decoding => TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The WebSocket message did not match the screen stream protocol.",
        ),
    }
}

fn error_details(error: &TrailError) -> Option<Vec<api::ErrorDetail>> {
    let details = trail_wire::safe_error_details(error);
    if details.is_empty() { None } else { Some(details) }
}

fn close_disposition_for_reason(reason: SessionHoldReleaseReason) -> DaemonScreenStreamCloseDisposition {
    match reason {
        SessionHoldReleaseReason::ClientRequest | SessionHoldReleaseReason::Disconnected => {
            DaemonScreenStreamCloseDisposition::Normal
        }
        SessionHoldReleaseReason::Cancelled | SessionHoldReleaseReason::DaemonShutdown => {
            DaemonScreenStreamCloseDisposition::GoingAway
        }
        SessionHoldReleaseReason::Invalidated => DaemonScreenStreamCloseDisposition::PolicyViolation,
    }
}

fn close_disposition_for_error(error: &StreamError) -> DaemonScreenStreamCloseDisposition {
    if matches!(error, StreamError::Decoding) {
        return DaemonScreenStreamCloseDisposition::ProtocolError;
    }
    match normalize(error).code {
        TrailErrorCode::InvalidArgument | TrailErrorCode::ProtocolMismatch => {
            DaemonScreenStreamCloseDisposition::ProtocolError
        }
        TrailErrorCode::Internal => DaemonScreenStreamCloseDisposition::UnexpectedServerError,
        TrailErrorCode::Cancelled | TrailErrorCode::DaemonUnavailable => DaemonScreenStreamCloseDisposition::GoingAway,
        _ => DaemonScreenStreamCloseDisposition::PolicyViolation,
    }
}

/// The frame's phase as a whole, as `InteractivePointerEvent::phase` defines it.
fn aggregate_pointer_phase(phases: &[InteractivePointerPhase]) -> InteractivePointerPhase {
    if phases.iter().all(|phase| *phase == InteractivePointerPhase::Began) {
        return InteractivePointerPhase::Began;
    }
    if phases.iter().all(|phase| matches!(phase, InteractivePointerPhase::Ended | InteractivePointerPhase::Cancelled)) {
        return if phases.contains(&InteractivePointerPhase::Cancelled) {
            InteractivePointerPhase::Cancelled
        } else {
            InteractivePointerPhase::Ended
        };
    }
    InteractivePointerPhase::Moved
}

fn pointer_event(request: &api::ScreenStreamPointer) -> TrailResult<InteractivePointerEvent> {
    let contacts = request
        .contacts
        .iter()
        .map(|contact| {
            let id = u8::try_from(contact.id).map_err(|_| {
                TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    format!(
                        "A pointer contact ID must be 0 through {}.",
                        InteractivePointerContact::MAXIMUM_IDENTIFIER
                    ),
                )
            })?;
            InteractivePointerContact::new(id, contact.phase, NormalizedPoint::new(contact.point.x, contact.point.y)?)
        })
        .collect::<TrailResult<Vec<_>>>()?;
    InteractivePointerEvent::new(request.gesture_id.clone(), request.gesture_sequence, contacts)
}

fn interactive_command(source: &api::ScreenStreamCommand) -> TrailResult<ScreenStreamInteractiveCommand> {
    use api::ScreenStreamCommandKind as Kind;
    // `degrees` belongs to `hinge` and `orientation` to `orientation` only.
    if source.command != Kind::Hinge && source.degrees.is_some() {
        return Err(invalid_message("command.degrees"));
    }
    if source.command != Kind::Orientation && source.orientation.is_some() {
        return Err(invalid_message("command.orientation"));
    }
    if source.command != Kind::Button && source.button.is_some() {
        return Err(invalid_message("command.button"));
    }
    if source.command != Kind::Button && source.button_phase.is_some() {
        return Err(invalid_message("command.buttonPhase"));
    }
    let no_text = || if source.text.is_some() { Err(invalid_message("command.text")) } else { Ok(()) };
    match source.command {
        Kind::Type => {
            let Some(text) = &source.text else { return Err(invalid_message("command.text")) };
            require_bounded_nonempty(text, "command.text", 16_384)?;
            Ok(ScreenStreamInteractiveCommand::TypeFocused(text.clone()))
        }
        Kind::Home => no_text().map(|()| ScreenStreamInteractiveCommand::Home),
        Kind::Back => no_text().map(|()| ScreenStreamInteractiveCommand::Back),
        Kind::AppSwitcher => no_text().map(|()| ScreenStreamInteractiveCommand::AppSwitcher),
        Kind::Shake => no_text().map(|()| ScreenStreamInteractiveCommand::Shake),
        Kind::Hinge => {
            no_text()?;
            match source.degrees {
                Some(degrees) if degrees.is_finite() && (0.0..=180.0).contains(&degrees) => {
                    Ok(ScreenStreamInteractiveCommand::FoldDrive(DeviceFoldDrive::Hinge { degrees }))
                }
                _ => Err(invalid_message("command.degrees")),
            }
        }
        Kind::Orientation => {
            no_text()?;
            let Some(orientation) = source.orientation else { return Err(invalid_message("command.orientation")) };
            Ok(ScreenStreamInteractiveCommand::Orientation(orientation))
        }
        Kind::Button => {
            no_text()?;
            let Some(button) = source.button else { return Err(invalid_message("command.button")) };
            let Some(phase) = source.button_phase else { return Err(invalid_message("command.buttonPhase")) };
            Ok(ScreenStreamInteractiveCommand::Button(button, phase))
        }
    }
}

/// A touch's fields as `stream.touch` carries them.
struct WireTouch {
    touch_id: String,
    kind: api::ScreenStreamTouchKind,
    driver: api::ScreenStreamTouchDriver,
    points: Vec<api::ScreenStreamTouchPoint>,
    duration_ms: Option<i64>,
    contacts: Option<Vec<api::ScreenStreamPointerContact>>,
    author: Option<api::ClientAuthor>,
}

fn wire_touch(touch: &ScreenTouchEvent) -> WireTouch {
    fn driver(driver: ScreenVideoDriver) -> api::ScreenStreamTouchDriver {
        match driver {
            ScreenVideoDriver::Human => api::ScreenStreamTouchDriver::Human,
            ScreenVideoDriver::Agent => api::ScreenStreamTouchDriver::Agent,
        }
    }
    fn clamped(value: u64) -> i64 {
        i64::try_from(value).unwrap_or(i64::MAX)
    }
    match touch {
        ScreenTouchEvent::Gesture(gesture) => WireTouch {
            touch_id: gesture.touch_id.clone(),
            kind: match gesture.kind {
                ScreenTouchKind::Tap => api::ScreenStreamTouchKind::Tap,
                ScreenTouchKind::DoubleTap => api::ScreenStreamTouchKind::DoubleTap,
                ScreenTouchKind::LongPress => api::ScreenStreamTouchKind::LongPress,
                ScreenTouchKind::Swipe => api::ScreenStreamTouchKind::Swipe,
                ScreenTouchKind::Drag => api::ScreenStreamTouchKind::Drag,
            },
            driver: driver(gesture.driver),
            // The channel carries at most three points a touch (start, middle, end): a
            // multi-finger pinch or rotation comes with each finger's whole path, which the video
            // keeps.
            points: DaemonScreenStreamWireSession::wire_path(&gesture.points)
                .into_iter()
                .map(|point| api::ScreenStreamTouchPoint { x: point.x, y: point.y, ms: clamped(point.ms) })
                .collect(),
            duration_ms: Some(clamped(gesture.duration_milliseconds)),
            contacts: None,
            author: gesture.author.as_ref().map(trail_wire::client_author),
        },
        ScreenTouchEvent::Pointer(pointer) => WireTouch {
            touch_id: pointer.gesture_id.clone(),
            kind: api::ScreenStreamTouchKind::Pointer,
            driver: driver(pointer.driver),
            // A pointer frame has no path: each finger is a contact with its own phase.
            points: Vec::new(),
            duration_ms: None,
            contacts: Some(
                pointer
                    .contacts
                    .iter()
                    .map(|contact| api::ScreenStreamPointerContact {
                        id: i32::from(contact.id),
                        phase: contact.phase,
                        point: api::NormalizedPoint { x: contact.point.x, y: contact.point.y },
                    })
                    .collect(),
            ),
            author: pointer.author.as_ref().map(trail_wire::client_author),
        },
    }
}

fn statistics_payload(
    source: &ScreenStreamStatistics,
    transport: &DaemonScreenStreamTransportStatisticsSnapshot,
) -> TrailResult<api::ScreenStreamStatisticsPayload> {
    let source = source.with_transport(ScreenStreamTransportStatistics {
        written_media_count: transport.written_media_count,
        written_media_byte_count: transport.written_media_byte_count,
        // The binary frame stays a header and a payload written apart: no envelope is built.
        wire_payload_materialization_count: 0,
        wire_payload_materialized_byte_count: 0,
        buffered_element_count: transport.buffered_element_count,
        buffered_byte_count: transport.buffered_byte_count,
        write_in_flight_count: transport.write_in_flight_count,
        pending_send_count: transport.pending_send_count,
        active_stream_task_count: transport.active_stream_task_count,
        queue_nanoseconds: runtime_duration_histogram(&transport.queue_nanoseconds)?,
        write_nanoseconds: runtime_duration_histogram(&transport.write_nanoseconds)?,
    });
    let producer = &source.producer;
    let subscriber = &source.subscriber;
    let transport = &source.transport;
    Ok(api::ScreenStreamStatisticsPayload {
        sampled_at_monotonic_nanoseconds: source.sampled_at_monotonic_nanoseconds,
        epoch: source.epoch.raw_value(),
        producer: api::ScreenStreamProducerStatistics {
            captured_frame_count: producer.captured_frame_count,
            coalesced_frame_count: producer.coalesced_frame_count,
            producer_dropped_frame_count: producer.producer_dropped_frame_count,
            encoded_frame_count: producer.encoded_frame_count,
            keyframe_count: producer.keyframe_count,
            encoded_byte_count: producer.encoded_byte_count,
            stable_pixel_copy_count: producer.stable_pixel_copy_count,
            stable_pixel_copied_byte_count: producer.stable_pixel_copied_byte_count,
            encoded_payload_materialization_count: producer.encoded_payload_materialization_count,
            encoded_payload_materialized_byte_count: producer.encoded_payload_materialized_byte_count,
            active_source_count: producer.active_source_count,
            active_encoder_count: producer.active_encoder_count,
            active_subscriber_count: producer.active_subscriber_count,
            registered_framebuffer_callback_count: producer.registered_framebuffer_callback_count,
            encode_in_flight_count: producer.encode_in_flight_count,
            pending_frame_count: producer.pending_frame_count,
            capture_to_encode_start_nanoseconds: duration_histogram(&producer.capture_to_encode_start_nanoseconds),
            encode_nanoseconds: duration_histogram(&producer.encode_nanoseconds),
        },
        subscriber: api::ScreenStreamSubscriberStatistics {
            dropped_frame_count: subscriber.dropped_frame_count,
            resynchronization_count: subscriber.resynchronization_count,
            buffered_chunk_count: subscriber.buffered_chunk_count,
            buffered_byte_count: subscriber.buffered_byte_count,
            awaiting_keyframe_count: subscriber.awaiting_keyframe_count,
            queue_nanoseconds: duration_histogram(&subscriber.queue_nanoseconds),
            first_synchronization_point_nanoseconds: duration_histogram(
                &subscriber.first_synchronization_point_nanoseconds,
            ),
        },
        transport: api::ScreenStreamTransportStatistics {
            written_media_count: transport.written_media_count,
            written_media_byte_count: transport.written_media_byte_count,
            wire_payload_materialization_count: transport.wire_payload_materialization_count,
            wire_payload_materialized_byte_count: transport.wire_payload_materialized_byte_count,
            buffered_element_count: transport.buffered_element_count,
            buffered_byte_count: transport.buffered_byte_count,
            write_in_flight_count: transport.write_in_flight_count,
            pending_send_count: transport.pending_send_count,
            active_stream_task_count: transport.active_stream_task_count,
            queue_nanoseconds: duration_histogram(&transport.queue_nanoseconds),
            write_nanoseconds: duration_histogram(&transport.write_nanoseconds),
        },
    })
}

fn runtime_duration_histogram(
    source: &DaemonScreenStreamDurationHistogramSnapshot,
) -> TrailResult<ScreenStreamDurationHistogram> {
    ScreenStreamDurationHistogram::new(
        source.sample_count,
        source.total_nanoseconds,
        source.maximum_nanoseconds,
        &source.cumulative_bucket_counts,
    )
}

/// A histogram as the contract carries it; its fifteen buckets are the Runtime's by type.
fn duration_histogram(source: &ScreenStreamDurationHistogram) -> api::ScreenStreamDurationHistogram {
    api::ScreenStreamDurationHistogram {
        sample_count: source.sample_count,
        total_nanoseconds: source.total_nanoseconds,
        maximum_nanoseconds: source.maximum_nanoseconds,
        cumulative_bucket_counts: source.cumulative_bucket_counts.to_vec(),
    }
}
