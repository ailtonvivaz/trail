//! The state of one screen stream across its connections: who consumes it, which controls await
//! an answer, which media may come next, and when a lost connection is opened again.
//!
//! The lock is never held across an await; every step that waited checks the connection token and
//! the phase again before acting.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use tokio::sync::oneshot;
use trail_base::{OnDrop, SharedClock, run_to_completion};

use super::screen_stream::{
    ScreenPointerEvent, ScreenStreamCommand, ScreenStreamEvent, ScreenStreamOpened, ScreenStreamReady,
    ScreenStreamReconnect,
};
use super::screen_stream_binary_codec::{
    EncodedScreenChunk, ScreenStreamBinaryCodec, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEpoch,
    ScreenStreamFormat, ScreenStreamGeometry,
};
use super::screen_stream_mapping::{self as mapping, identity};
use super::screen_stream_protocol::{Connected, OpenRequest, ScreenStreamProtocol, ScreenStreamWireEvent};
use super::screen_stream_socket::{ScreenStreamSocket, ScreenStreamSocketFactory, ScreenStreamSocketMessage};
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

const MAXIMUM_PENDING_CONTROLS: usize = 2;
const MAXIMUM_PENDING_EVENTS: usize = 8;
const MAXIMUM_TERMINAL_WAITERS: usize = 4;

type Socket = Arc<dyn ScreenStreamSocket>;
type ControlResult = oneshot::Sender<TrailClientResult<()>>;

#[derive(Clone)]
struct ReconnectPlan {
    attempt: usize,
    delay_nanoseconds: u64,
    deadline_nanoseconds: u64,
    error: TrailClientError,
}

impl ReconnectPlan {
    fn is_same(&self, other: &Self) -> bool {
        self.attempt == other.attempt
            && self.delay_nanoseconds == other.delay_nanoseconds
            && self.deadline_nanoseconds == other.deadline_nanoseconds
    }

    fn event(&self) -> ScreenStreamEvent {
        ScreenStreamEvent::Reconnecting(ScreenStreamReconnect {
            attempt: self.attempt,
            delay_milliseconds: self.delay_nanoseconds / 1_000_000,
            cause: self.error.code,
        })
    }
}

enum Phase {
    Active,
    Reconnecting(ReconnectPlan),
    Closing { request_id: String },
    Terminal(TrailClientResult<()>),
}

enum PendingControl {
    Keyframe,
    Ping { client_sent_at_monotonic_nanoseconds: u64 },
    Pointer(ScreenPointerEvent),
    Command(ScreenStreamCommand),
}

impl PendingControl {
    fn is_interactive(&self) -> bool {
        matches!(self, Self::Pointer(_) | Self::Command(_))
    }
}

/// The last media chunk accepted on the current connection.
struct Media {
    epoch: ScreenStreamEpoch,
    sequence: u64,
    captured_at_nanoseconds: u64,
    kind: ScreenStreamChunkKind,
    geometry: ScreenStreamGeometry,
}

struct Inner {
    socket: Option<Socket>,
    connection_token: u64,
    opened: ScreenStreamOpened,
    phase: Phase,
    cleanup_completed: bool,
    pending_events: VecDeque<ScreenStreamEvent>,
    consumer_id: Option<u64>,
    control_sequence: u64,
    pending_controls: HashMap<String, PendingControl>,
    control_results: HashMap<String, ControlResult>,
    media: Option<Media>,
    configuration_epoch: Option<ScreenStreamEpoch>,
    ready_epoch: Option<ScreenStreamEpoch>,
    receive_token: Option<u64>,
    terminal_waiters: Vec<ControlResult>,
}

/// A receive claimed on the current connection.
struct Receive {
    socket: Socket,
    token: u64,
}

/// What one received message asks for, decided under the lock.
enum Received {
    Nothing,
    Event(ScreenStreamEvent),
    /// The daemon acknowledged the end of the stream.
    Closed(ScreenStreamEvent),
    /// The daemon ended the stream with an error.
    Failed(TrailClientError),
}

pub(super) struct ScreenStreamConnectionState {
    request: OpenRequest,
    socket_factory: Arc<dyn ScreenStreamSocketFactory>,
    clock: SharedClock,
    fenced_session_id: String,
    fenced_generation: u64,
    consumers: AtomicU64,
    inner: Mutex<Inner>,
}

impl ScreenStreamConnectionState {
    pub fn new(
        request: OpenRequest,
        socket_factory: Arc<dyn ScreenStreamSocketFactory>,
        clock: SharedClock,
        connected: Connected,
    ) -> Arc<Self> {
        let Connected { socket, opened } = connected;
        Arc::new(Self {
            request,
            socket_factory,
            clock,
            fenced_session_id: opened.session_id.clone(),
            fenced_generation: opened.generation,
            consumers: AtomicU64::new(0),
            inner: Mutex::new(Inner {
                socket: Some(socket),
                connection_token: 0,
                pending_events: VecDeque::from([ScreenStreamEvent::Opened(opened.clone())]),
                opened,
                phase: Phase::Active,
                cleanup_completed: false,
                consumer_id: None,
                control_sequence: 1,
                pending_controls: HashMap::new(),
                control_results: HashMap::new(),
                media: None,
                configuration_epoch: None,
                ready_epoch: None,
                receive_token: None,
                terminal_waiters: Vec::new(),
            }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn new_consumer_id(&self) -> u64 {
        self.consumers.fetch_add(1, Ordering::Relaxed)
    }

    pub async fn next(self: &Arc<Self>, consumer_id: u64) -> TrailClientResult<Option<ScreenStreamEvent>> {
        {
            let mut inner = self.lock();
            if inner.consumer_id.is_some_and(|owner| owner != consumer_id) {
                return Err(invalid_argument("A screen stream supports exactly one event consumer."));
            }
            inner.consumer_id = Some(consumer_id);
        }
        let guard = OnDrop::new(|| self.finish_detached(consumer_cancelled()));
        let event = self.next_event().await;
        guard.disarm();
        event
    }

    pub async fn request_keyframe(self: &Arc<Self>) -> TrailClientResult<()> {
        self.send_control(PendingControl::Keyframe, None).await
    }

    pub async fn ping(self: &Arc<Self>) -> TrailClientResult<()> {
        let client_sent_at_monotonic_nanoseconds = self.clock.now();
        self.send_control(PendingControl::Ping { client_sent_at_monotonic_nanoseconds }, None).await
    }

    pub async fn send_pointer(self: &Arc<Self>, event: ScreenPointerEvent) -> TrailClientResult<()> {
        self.send_confirmed(PendingControl::Pointer(event)).await
    }

    pub async fn send_command(self: &Arc<Self>, command: ScreenStreamCommand) -> TrailClientResult<()> {
        self.send_confirmed(PendingControl::Command(command)).await
    }

    async fn send_confirmed(self: &Arc<Self>, control: PendingControl) -> TrailClientResult<()> {
        let (result, answered) = oneshot::channel();
        self.send_control(control, Some(result)).await?;
        answered.await.unwrap_or_else(|_| Err(closed_before_pointer_completed()))
    }

    pub async fn close(self: &Arc<Self>) -> TrailClientResult<()> {
        let guard = OnDrop::new(|| self.finish_detached(close_cancelled()));
        let result = self.close_connection().await;
        guard.disarm();
        result
    }

    /// Sends in a task of its own: a control that is registered must reach the socket.
    async fn send_control(
        self: &Arc<Self>,
        control: PendingControl,
        result: Option<ControlResult>,
    ) -> TrailClientResult<()> {
        let state = self.clone();
        run_to_completion(async move { state.transmit(control, result).await }).await
    }

    async fn transmit(
        self: Arc<Self>,
        control: PendingControl,
        result: Option<ControlResult>,
    ) -> TrailClientResult<()> {
        let (socket, token, request_id, text) = {
            let mut inner = self.lock();
            if control.is_interactive() && inner.pending_controls.values().any(PendingControl::is_interactive) {
                return Err(invalid_argument(match control {
                    PendingControl::Pointer(_) => "A screen stream allows only one pointer phase in flight.",
                    _ => "A screen stream allows only one interactive command in flight.",
                }));
            }
            let socket = match (&inner.phase, &inner.socket) {
                (Phase::Active, Some(socket)) => socket.clone(),
                _ => return Err(terminal_or_unavailable(&inner)),
            };
            if inner.pending_controls.len() >= MAXIMUM_PENDING_CONTROLS {
                return Err(invalid_argument("A screen stream allows at most two pending control requests."));
            }
            let request_id = mapping::make_request_id();
            let text = match &control {
                PendingControl::Keyframe => {
                    ScreenStreamProtocol::encode(&mapping::wire_screen_stream_request_keyframe(&request_id)?)?
                }
                PendingControl::Ping { client_sent_at_monotonic_nanoseconds } => ScreenStreamProtocol::encode(
                    &mapping::wire_screen_stream_ping(&request_id, *client_sent_at_monotonic_nanoseconds)?,
                )?,
                PendingControl::Pointer(event) => {
                    ScreenStreamProtocol::encode(&mapping::wire_screen_stream_pointer(&request_id, event)?)?
                }
                PendingControl::Command(command) => {
                    ScreenStreamProtocol::encode(&mapping::wire_screen_stream_command(&request_id, command)?)?
                }
            };
            inner.pending_controls.insert(request_id.clone(), control);
            if let Some(result) = result {
                inner.control_results.insert(request_id.clone(), result);
            }
            (socket, inner.connection_token, request_id, text)
        };

        let sent = socket.send(text).await;
        let error = {
            let mut inner = self.lock();
            if !(is_current(&inner, token) && matches!(inner.phase, Phase::Active)) {
                return Err(terminal_or_unavailable(&inner));
            }
            let Err(error) = sent else { return Ok(()) };
            inner.pending_controls.remove(&request_id);
            if let Some(result) = inner.control_results.remove(&request_id) {
                answer(result, Err(error.clone()));
            }
            error
        };
        if self.can_reconnect(&error) {
            let reconnecting = self.begin_reconnect(error.clone()).await?;
            enqueue(&mut self.lock(), reconnecting)?;
        } else {
            self.finish(Err(error.clone())).await;
        }
        Err(error)
    }

    async fn next_event(self: &Arc<Self>) -> TrailClientResult<Option<ScreenStreamEvent>> {
        enum Step {
            Receive(Receive),
            Reconnect(ReconnectPlan, u64),
            WaitForTerminal,
        }
        loop {
            let step = {
                let mut inner = self.lock();
                if let Some(event) = inner.pending_events.pop_front() {
                    return Ok(Some(event));
                }
                match &inner.phase {
                    Phase::Active => Step::Receive(
                        claim_receive(&mut inner)
                            .ok_or_else(|| ScreenStreamProtocol::protocol_error("receive_state"))?,
                    ),
                    Phase::Reconnecting(plan) => Step::Reconnect(plan.clone(), inner.connection_token),
                    Phase::Closing { .. } => match claim_receive(&mut inner) {
                        Some(receive) => Step::Receive(receive),
                        None => Step::WaitForTerminal,
                    },
                    Phase::Terminal(result) => {
                        if inner.cleanup_completed {
                            return result.clone().map(|()| None);
                        }
                        Step::WaitForTerminal
                    }
                }
            };
            match step {
                Step::Receive(receive) => {
                    if let Some(event) = self.receive_one(receive).await? {
                        return Ok(Some(event));
                    }
                }
                Step::Reconnect(plan, token) => return self.reconnect(plan, token).await,
                Step::WaitForTerminal => {
                    self.wait_for_terminal().await?;
                    return Ok(None);
                }
            }
        }
    }

    async fn receive_one(
        self: &Arc<Self>,
        receive: Receive,
    ) -> TrailClientResult<Option<ScreenStreamEvent>> {
        let Receive { socket, token } = receive;
        let message = socket.receive().await;
        let (received, ended) = {
            let mut inner = self.lock();
            if inner.receive_token == Some(token) {
                inner.receive_token = None;
            }
            if !is_current(&inner, token) {
                return Ok(None);
            }
            let received = message.and_then(|message| self.accept(&mut inner, message));
            // The stream turns terminal under the same lock that read the message ending it.
            let ended = match &received {
                Ok(Received::Closed(_)) => self.begin_finish(&mut inner, Ok(())),
                Ok(Received::Failed(error)) => self.begin_finish(&mut inner, Err(error.clone())),
                _ => None,
            };
            (received, ended)
        };
        if let Some(ended) = ended {
            self.complete_finish(ended).await;
        }
        match received {
            Ok(Received::Nothing) => Ok(None),
            Ok(Received::Event(event) | Received::Closed(event)) => Ok(Some(event)),
            Ok(Received::Failed(error)) => self.handle_connection_failure(error).await,
            Err(error) => self.handle_connection_failure(error).await,
        }
    }

    fn accept(&self, inner: &mut Inner, message: ScreenStreamSocketMessage) -> TrailClientResult<Received> {
        match message {
            ScreenStreamSocketMessage::Binary(data) => {
                // Media the daemon wrote before it read our `stream.close` is still in flight
                // while we wait for `stream.closed`: it is well-formed and owed to nobody, so it
                // is decoded (a malformed frame still fails) and dropped. Any other phase has no
                // business receiving media.
                let closing = match inner.phase {
                    Phase::Active => false,
                    Phase::Closing { .. } => true,
                    Phase::Reconnecting(_) | Phase::Terminal(_) => {
                        return Err(ScreenStreamProtocol::protocol_error("binary_event_phase"));
                    }
                };
                let (chunk, companion) = ScreenStreamBinaryCodec::decode_tagged(data)?;
                if closing {
                    return Ok(Received::Nothing);
                }
                if companion {
                    if chunk.codec != ScreenStreamCodec::H264 || chunk.format != ScreenStreamFormat::Avcc {
                        return Err(ScreenStreamProtocol::protocol_error("companion_media_profile"));
                    }
                    return Ok(Received::Event(ScreenStreamEvent::Companion(chunk)));
                }
                validate_media(inner, chunk).map(Received::Event)
            }
            ScreenStreamSocketMessage::Text(text) => self.accept_text(inner, &text),
        }
    }

    fn accept_text(&self, inner: &mut Inner, text: &str) -> TrailClientResult<Received> {
        use ScreenStreamWireEvent as Event;

        let protocol_error = ScreenStreamProtocol::protocol_error;
        let version = self.request.endpoint.protocol_version;
        let event = ScreenStreamProtocol::decode_active_event(text)?;
        let expected_sequence = inner.control_sequence.checked_add(1);
        if Some(event.sequence()) != expected_sequence {
            return Err(protocol_error("sequence"));
        }
        inner.control_sequence = event.sequence();

        match event {
            Event::Statistics(source) => {
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                let statistics = mapping::screen_stream_statistics(source.statistics)?;
                if inner.media.as_ref().is_some_and(|media| statistics.epoch < media.epoch.raw_value) {
                    return Err(protocol_error("statistics_epoch"));
                }
                Ok(Received::Event(ScreenStreamEvent::Statistics(Box::new(statistics))))
            }
            Event::Touch(source) => {
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                Ok(Received::Event(ScreenStreamEvent::Touch(mapping::screen_stream_touch(source)?)))
            }
            Event::KeyframeRequested(source) => {
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                match inner.pending_controls.remove(&source.correlation_id) {
                    Some(PendingControl::Keyframe) => Ok(Received::Nothing),
                    _ => Err(protocol_error("control_correlation_id")),
                }
            }
            Event::Pong(source) => {
                let Some(&PendingControl::Ping { client_sent_at_monotonic_nanoseconds }) =
                    inner.pending_controls.get(&source.correlation_id)
                else {
                    return Err(protocol_error("control_correlation_id"));
                };
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if source.client_sent_at_monotonic_nanoseconds != client_sent_at_monotonic_nanoseconds
                    || source.server_received_at_monotonic_nanoseconds
                        > source.server_sent_at_monotonic_nanoseconds
                {
                    return Err(mapping::invalid_output("screenStream.pong.timestamps"));
                }
                inner.pending_controls.remove(&source.correlation_id);
                Ok(Received::Nothing)
            }
            Event::PointerAccepted(source) => {
                let expected = pending_pointer(inner, &source.correlation_id)?;
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if source.gesture_id != expected.gesture_id
                    || source.gesture_sequence != expected.sequence
                    || source.phase != expected.phase()
                {
                    return Err(mapping::invalid_output("screenStream.pointerAccepted"));
                }
                resolve(inner, &source.correlation_id, Ok(()));
                Ok(Received::Nothing)
            }
            Event::PointerRejected(source) => {
                let expected = pending_pointer(inner, &source.correlation_id)?;
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if source.gesture_id != expected.gesture_id
                    || source.gesture_sequence != expected.sequence
                    || source.phase != expected.phase()
                {
                    return Err(mapping::invalid_output("screenStream.pointerRejected"));
                }
                let error = mapping::screen_stream_error(
                    source.error_code,
                    source.error_message,
                    source.retryable,
                    source.correlation_id.clone(),
                    source.error_details,
                )?;
                resolve(inner, &source.correlation_id, Err(error));
                Ok(Received::Nothing)
            }
            Event::CommandAccepted(source) => {
                let expected = pending_command_kind(inner, &source.correlation_id)?;
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if source.command != expected {
                    return Err(mapping::invalid_output("screenStream.commandAccepted"));
                }
                resolve(inner, &source.correlation_id, Ok(()));
                Ok(Received::Nothing)
            }
            Event::CommandRejected(source) => {
                let expected = pending_command_kind(inner, &source.correlation_id)?;
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if source.command != expected {
                    return Err(mapping::invalid_output("screenStream.commandRejected"));
                }
                let error = mapping::screen_stream_error(
                    source.error_code,
                    source.error_message,
                    source.retryable,
                    source.correlation_id.clone(),
                    source.error_details,
                )?;
                resolve(inner, &source.correlation_id, Err(error));
                Ok(Received::Nothing)
            }
            Event::Closed(source) => {
                mapping::validate_active_identity(identity!(source), version, &inner.opened)?;
                if let Phase::Closing { request_id } = &inner.phase
                    && source.correlation_id != *request_id
                {
                    return Err(protocol_error("close_correlation_id"));
                }
                Ok(Received::Closed(ScreenStreamEvent::Closed(mapping::screen_stream_closed(source))))
            }
            Event::ActiveError(source) => {
                Ok(Received::Failed(mapping::screen_stream_active_error(source, version, &inner.opened)?))
            }
            Event::Opened(_) | Event::PreOpenError(_) => Err(protocol_error("event_phase")),
        }
    }

    async fn reconnect(
        self: &Arc<Self>,
        plan: ReconnectPlan,
        token: u64,
    ) -> TrailClientResult<Option<ScreenStreamEvent>> {
        let error = match self.attempt_reconnect(&plan, token).await {
            Ok(opened) => return Ok(Some(ScreenStreamEvent::Opened(opened))),
            Err(error) => error,
        };
        let (failure, ended) = {
            let mut inner = self.lock();
            if matches!(inner.phase, Phase::Terminal(_)) {
                (None, None)
            } else {
                let next_delay = ScreenStreamProtocol::RECONNECT_DELAYS_NANOSECONDS.get(plan.attempt);
                let retrying = is_current_reconnect(&inner, &plan, token) && self.can_reconnect(&error);
                let failure = match next_delay {
                    Some(&delay) if retrying => {
                        let start = self.clock.now().checked_add(delay);
                        if start.is_some_and(|start| start <= plan.deadline_nanoseconds) {
                            let next = ReconnectPlan {
                                attempt: plan.attempt + 1,
                                delay_nanoseconds: delay,
                                deadline_nanoseconds: plan.deadline_nanoseconds,
                                error,
                            };
                            let event = next.event();
                            inner.phase = Phase::Reconnecting(next);
                            return Ok(Some(event));
                        }
                        window_expired()
                    }
                    _ => error,
                };
                let ended = self.begin_finish(&mut inner, Err(failure.clone()));
                (Some(failure), ended)
            }
        };
        if let Some(ended) = ended {
            self.complete_finish(ended).await;
        }
        match failure {
            Some(failure) => Err(failure),
            None => {
                self.wait_for_terminal().await?;
                Ok(None)
            }
        }
    }

    async fn attempt_reconnect(
        &self,
        plan: &ReconnectPlan,
        token: u64,
    ) -> TrailClientResult<ScreenStreamOpened> {
        self.clock.sleep_for(Duration::from_nanos(plan.delay_nanoseconds)).await;
        self.require_current_reconnect(plan, token)?;
        let now = self.clock.now();
        if now > plan.deadline_nanoseconds {
            return Err(window_expired());
        }
        let connected = ScreenStreamProtocol::connect(
            &self.request,
            true,
            plan.deadline_nanoseconds - now,
            self.socket_factory.as_ref(),
        )
        .await?;
        let installed = {
            let mut inner = self.lock();
            let opened = &connected.opened;
            if !is_current_reconnect(&inner, plan, token) {
                Err(terminal_or_unavailable(&inner))
            } else if self.clock.now() > plan.deadline_nanoseconds {
                Err(window_expired())
            } else if opened.device_id != self.request.device_id
                || opened.session_id != self.fenced_session_id
                || opened.generation != self.fenced_generation
            {
                Err(ScreenStreamProtocol::protocol_error("reconnect_identity"))
            } else {
                inner.socket = Some(connected.socket.clone());
                inner.connection_token += 1;
                inner.opened = opened.clone();
                inner.phase = Phase::Active;
                reset_connection_validation(&mut inner);
                Ok(opened.clone())
            }
        };
        if installed.is_err() {
            connected.socket.close().await;
        }
        installed
    }

    fn require_current_reconnect(&self, plan: &ReconnectPlan, token: u64) -> TrailClientResult<()> {
        let inner = self.lock();
        if is_current_reconnect(&inner, plan, token) { Ok(()) } else { Err(terminal_or_unavailable(&inner)) }
    }

    async fn handle_connection_failure(
        self: &Arc<Self>,
        error: TrailClientError,
    ) -> TrailClientResult<Option<ScreenStreamEvent>> {
        let terminal = matches!(self.lock().phase, Phase::Terminal(_));
        if terminal {
            self.wait_for_terminal().await?;
            return Ok(None);
        }
        let active = matches!(self.lock().phase, Phase::Active);
        if !(active && self.can_reconnect(&error)) {
            self.finish(Err(error.clone())).await;
            return Err(error);
        }
        self.begin_reconnect(error).await.map(Some)
    }

    fn can_reconnect(&self, error: &TrailClientError) -> bool {
        !self.request.watch && ScreenStreamProtocol::can_reconnect(error)
    }

    async fn begin_reconnect(
        self: &Arc<Self>,
        error: TrailClientError,
    ) -> TrailClientResult<ScreenStreamEvent> {
        let (socket, event) = {
            let mut inner = self.lock();
            if !(matches!(inner.phase, Phase::Active) && self.can_reconnect(&error)) {
                return Err(terminal_or_unavailable(&inner));
            }
            let Some(socket) = inner.socket.take() else { return Err(terminal_or_unavailable(&inner)) };
            let plan = ReconnectPlan {
                attempt: 1,
                delay_nanoseconds: ScreenStreamProtocol::RECONNECT_DELAYS_NANOSECONDS[0],
                deadline_nanoseconds: self
                    .clock
                    .now()
                    .saturating_add(ScreenStreamProtocol::RECONNECT_WINDOW_NANOSECONDS),
                error: error.clone(),
            };
            let event = plan.event();
            inner.connection_token += 1;
            inner.phase = Phase::Reconnecting(plan);
            fail_control_results(&mut inner, &error);
            reset_connection_validation(&mut inner);
            (socket, event)
        };
        run_to_completion(async move { socket.close().await }).await;
        let terminal = matches!(self.lock().phase, Phase::Terminal(_));
        if terminal {
            self.wait_for_terminal().await?;
            return Err(terminal_or_unavailable(&self.lock()));
        }
        Ok(event)
    }

    async fn close_connection(self: &Arc<Self>) -> TrailClientResult<()> {
        enum Step {
            Wait,
            Finish,
            Send(Socket, u64, String),
        }
        let step = {
            let mut inner = self.lock();
            match (&inner.phase, inner.socket.clone()) {
                (Phase::Terminal(_) | Phase::Closing { .. }, _) => Step::Wait,
                (Phase::Reconnecting(_), _) | (Phase::Active, None) => Step::Finish,
                (Phase::Active, Some(socket)) => {
                    let request_id = mapping::make_request_id();
                    let text = ScreenStreamProtocol::encode(&mapping::wire_screen_stream_close(&request_id)?)?;
                    inner.phase = Phase::Closing { request_id };
                    Step::Send(socket, inner.connection_token, text)
                }
            }
        };
        let (socket, token, text) = match step {
            Step::Wait => return self.wait_for_terminal().await,
            Step::Finish => {
                self.finish(Ok(())).await;
                return Ok(());
            }
            Step::Send(socket, token, text) => (socket, token, text),
        };
        let sent = socket.send(text).await;
        if !is_current(&self.lock(), token) {
            return self.wait_for_terminal().await;
        }
        if let Err(error) = sent {
            self.finish(Err(error.clone())).await;
            return Err(error);
        }

        loop {
            let receive = {
                let mut inner = self.lock();
                if matches!(inner.phase, Phase::Terminal(_)) { None } else { claim_receive(&mut inner) }
            };
            // Terminal, or the consumer is receiving and will see the acknowledgement.
            let Some(receive) = receive else { return self.wait_for_terminal().await };
            if let Some(event @ ScreenStreamEvent::Closed(_)) = self.receive_one(receive).await? {
                enqueue(&mut self.lock(), event)?;
            }
        }
    }

    /// The result of the stream once its socket is closed. Dropping the wait cancels the stream.
    async fn wait_for_terminal(self: &Arc<Self>) -> TrailClientResult<()> {
        let ended = {
            let mut inner = self.lock();
            if let Phase::Terminal(result) = &inner.phase
                && inner.cleanup_completed
            {
                return result.clone();
            }
            inner.terminal_waiters.retain(|waiter| !waiter.is_closed());
            if inner.terminal_waiters.len() >= MAXIMUM_TERMINAL_WAITERS {
                return Err(invalid_argument("Too many concurrent screen stream close waiters."));
            }
            let (waiter, ended) = oneshot::channel();
            inner.terminal_waiters.push(waiter);
            ended
        };
        let guard = OnDrop::new(|| self.finish_detached(close_cancelled()));
        let result = ended.await;
        guard.disarm();
        // The sender only goes away unanswered when the runtime shuts down.
        result.unwrap_or_else(|_| Err(close_cancelled()))
    }

    pub fn cancel_from_drop(self: &Arc<Self>) {
        self.finish_detached(cancelled("The screen stream was released without an explicit close."));
    }

    /// Turns the stream terminal and fails what waits for an answer. `None` when it already was.
    fn begin_finish(&self, inner: &mut Inner, result: TrailClientResult<()>) -> Option<Finishing> {
        if matches!(inner.phase, Phase::Terminal(_)) {
            return None;
        }
        inner.phase = Phase::Terminal(result.clone());
        inner.cleanup_completed = false;
        let pointer_error = match &result {
            Ok(()) => closed_before_pointer_completed(),
            Err(error) => error.clone(),
        };
        fail_control_results(inner, &pointer_error);
        inner.pending_controls.clear();
        inner.connection_token += 1;
        inner.receive_token = None;
        Some(Finishing { socket: inner.socket.take(), result })
    }

    /// Closes the socket and wakes the waiters, to the end even if the caller is dropped.
    async fn complete_finish(self: &Arc<Self>, finishing: Finishing) {
        let state = self.clone();
        run_to_completion(async move { state.clean_up(finishing).await }).await;
    }

    async fn clean_up(&self, finishing: Finishing) {
        if let Some(socket) = finishing.socket {
            socket.close().await;
        }
        let waiters = {
            let mut inner = self.lock();
            inner.cleanup_completed = true;
            std::mem::take(&mut inner.terminal_waiters)
        };
        for waiter in waiters {
            answer(waiter, finishing.result.clone());
        }
    }

    async fn finish(self: &Arc<Self>, result: TrailClientResult<()>) {
        let finishing = self.begin_finish(&mut self.lock(), result);
        if let Some(finishing) = finishing {
            self.complete_finish(finishing).await;
        }
    }

    /// `finish` from a destructor: terminal at once, cleaned up in a task of its own.
    fn finish_detached(self: &Arc<Self>, error: TrailClientError) {
        let Some(finishing) = self.begin_finish(&mut self.lock(), Err(error)) else { return };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => {
                let state = self.clone();
                runtime.spawn(async move { state.clean_up(finishing).await });
            }
            // No runtime left to close on: dropping the socket ends its connection.
            Err(_) => self.lock().cleanup_completed = true,
        }
    }
}

struct Finishing {
    socket: Option<Socket>,
    result: TrailClientResult<()>,
}

fn answer(waiter: ControlResult, result: TrailClientResult<()>) {
    // A caller that stopped waiting has nobody to tell.
    let _ = waiter.send(result);
}

fn is_current(inner: &Inner, token: u64) -> bool {
    token == inner.connection_token && inner.socket.is_some()
}

fn is_current_reconnect(inner: &Inner, plan: &ReconnectPlan, token: u64) -> bool {
    token == inner.connection_token
        && matches!(&inner.phase, Phase::Reconnecting(current) if current.is_same(plan))
}

fn claim_receive(inner: &mut Inner) -> Option<Receive> {
    if inner.receive_token.is_some() {
        return None;
    }
    let socket = inner.socket.clone()?;
    inner.receive_token = Some(inner.connection_token);
    Some(Receive { socket, token: inner.connection_token })
}

fn enqueue(inner: &mut Inner, event: ScreenStreamEvent) -> TrailClientResult<()> {
    if inner.pending_events.len() >= MAXIMUM_PENDING_EVENTS {
        return Err(ScreenStreamProtocol::protocol_error("client_event_buffer"));
    }
    inner.pending_events.push_back(event);
    Ok(())
}

fn reset_connection_validation(inner: &mut Inner) {
    inner.control_sequence = 1;
    inner.pending_controls.clear();
    inner.media = None;
    inner.configuration_epoch = None;
    inner.ready_epoch = None;
    inner.pending_events.retain(|event| !matches!(event, ScreenStreamEvent::Ready(_)));
}

fn fail_control_results(inner: &mut Inner, error: &TrailClientError) {
    for (_, result) in inner.control_results.drain() {
        answer(result, Err(error.clone()));
    }
}

fn pending_pointer<'a>(inner: &'a Inner, request_id: &str) -> TrailClientResult<&'a ScreenPointerEvent> {
    match inner.pending_controls.get(request_id) {
        Some(PendingControl::Pointer(event)) if inner.control_results.contains_key(request_id) => Ok(event),
        _ => Err(ScreenStreamProtocol::protocol_error("control_correlation_id")),
    }
}

fn pending_command_kind(
    inner: &Inner,
    request_id: &str,
) -> TrailClientResult<trail_api::ScreenStreamCommandKind> {
    match inner.pending_controls.get(request_id) {
        Some(PendingControl::Command(command)) if inner.control_results.contains_key(request_id) => {
            Ok(mapping::wire_command_kind(command))
        }
        _ => Err(ScreenStreamProtocol::protocol_error("control_correlation_id")),
    }
}

fn resolve(inner: &mut Inner, request_id: &str, result: TrailClientResult<()>) {
    inner.pending_controls.remove(request_id);
    if let Some(waiter) = inner.control_results.remove(request_id) {
        answer(waiter, result);
    }
}

fn validate_media(inner: &mut Inner, chunk: EncodedScreenChunk) -> TrailClientResult<ScreenStreamEvent> {
    let protocol_error = ScreenStreamProtocol::protocol_error;
    // H.264 and HEVC both travel length-prefixed (AVCC framing); the configuration chunk
    // carries avcC or hvcC respectively. Annex B never reaches the client.
    if chunk.format != ScreenStreamFormat::Avcc {
        return Err(protocol_error("media_profile"));
    }
    match &inner.media {
        Some(last) => {
            if chunk.epoch < last.epoch {
                return Err(protocol_error("media_epoch"));
            }
            if chunk.epoch == last.epoch {
                if chunk.sequence <= last.sequence {
                    return Err(protocol_error("media_sequence"));
                }
                let advances = chunk.captured_at_monotonic_nanoseconds > last.captured_at_nanoseconds;
                let is_associated_keyframe = last.kind == ScreenStreamChunkKind::Configuration
                    && chunk.kind == ScreenStreamChunkKind::Keyframe
                    && chunk.captured_at_monotonic_nanoseconds == last.captured_at_nanoseconds;
                if !(advances || is_associated_keyframe) {
                    return Err(protocol_error("media_timestamp"));
                }
                if chunk.geometry != last.geometry {
                    return Err(protocol_error("media_geometry"));
                }
            } else {
                if chunk.kind != ScreenStreamChunkKind::Configuration {
                    return Err(protocol_error("epoch_configuration"));
                }
                inner.configuration_epoch = None;
                inner.ready_epoch = None;
            }
        }
        None if chunk.kind != ScreenStreamChunkKind::Configuration => {
            return Err(protocol_error("initial_configuration"));
        }
        None => {}
    }

    inner.media = Some(Media {
        epoch: chunk.epoch,
        sequence: chunk.sequence,
        captured_at_nanoseconds: chunk.captured_at_monotonic_nanoseconds,
        kind: chunk.kind,
        geometry: chunk.geometry,
    });
    match chunk.kind {
        ScreenStreamChunkKind::Configuration => {
            inner.configuration_epoch = Some(chunk.epoch);
            inner.ready_epoch = None;
        }
        ScreenStreamChunkKind::Keyframe => {
            if inner.configuration_epoch != Some(chunk.epoch) {
                return Err(protocol_error("keyframe_configuration"));
            }
            if inner.ready_epoch != Some(chunk.epoch) {
                inner.ready_epoch = Some(chunk.epoch);
                let ready =
                    ScreenStreamReady { epoch: chunk.epoch, sequence: chunk.sequence, geometry: chunk.geometry };
                enqueue(inner, ScreenStreamEvent::Ready(ready))?;
            }
        }
        ScreenStreamChunkKind::Delta => {
            if inner.ready_epoch != Some(chunk.epoch) {
                return Err(protocol_error("delta_readiness"));
            }
        }
    }
    Ok(ScreenStreamEvent::Chunk(chunk))
}

fn invalid_argument(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}

fn cancelled(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Cancelled, message)
}

fn consumer_cancelled() -> TrailClientError {
    cancelled("The screen stream consumer was cancelled.")
}

fn close_cancelled() -> TrailClientError {
    cancelled("Closing the screen stream was cancelled.")
}

fn closed_before_pointer_completed() -> TrailClientError {
    cancelled("The screen stream closed before the pointer phase completed.")
}

fn window_expired() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Timeout, "The screen stream reconnect window expired.")
}

fn terminal_or_unavailable(inner: &Inner) -> TrailClientError {
    match &inner.phase {
        Phase::Terminal(Ok(())) => cancelled("The screen stream is closed."),
        Phase::Terminal(Err(error)) => error.clone(),
        _ => TrailClientError::new(
            TrailClientErrorCode::DaemonUnavailable,
            "The screen stream is reconnecting or closing.",
        )
        .retryable(true),
    }
}
