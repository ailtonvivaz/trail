//! What the Session hold, log follow and Network event channels share: a text WebSocket behind a
//! trait, the stream of events a channel hands out, and the checks every channel makes.

use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt as _, Stream, StreamExt as _};
use serde::de::DeserializeOwned;
use tokio::sync::{Mutex as AsyncMutex, watch};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use trail_base::{
    Buffering, ContinuousRuntimeClock, EventSender, EventStream, RuntimeDeadlineOutcome, SharedClock, Yielded,
    event_stream, runtime_deadline, with_runtime_deadline,
};
use trail_logging::{Area, LogValue, Logger};

use crate::wire::{DaemonSocket, SocketConnectFailure, connect_socket};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "channel");

/// The largest message a channel accepts as an event.
pub(crate) const MAXIMUM_EVENT_BYTES: usize = 1_048_576;
/// The largest message the contract lets the daemon send; the transport refuses anything above it.
const MAXIMUM_TRANSPORT_BYTES: usize = 16 * 1_048_576;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ChannelMessage {
    Text(String),
    Binary(Vec<u8>),
}

/// How a socket failed; each channel words it as its own error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ChannelFailure {
    /// This side already closed it.
    Closed,
    /// The daemon answered the upgrade with this HTTP status.
    Handshake(u16),
    Transport,
}

pub(crate) type ChannelErrors = fn(ChannelFailure) -> TrailClientError;

#[async_trait]
pub(crate) trait ChannelSocket: Send + Sync {
    async fn send(&self, text: String) -> TrailClientResult<()>;
    async fn receive(&self) -> TrailClientResult<ChannelMessage>;
    /// Ends the connection and any `receive` in flight. Repeated calls do nothing.
    async fn close(&self);
}

#[async_trait]
pub(crate) trait ChannelSocketFactory: Send + Sync {
    async fn connect(&self, endpoint: &DaemonEndpoint) -> TrailClientResult<Arc<dyn ChannelSocket>>;
}

pub(crate) struct SystemChannelSocketFactory {
    path: &'static str,
    errors: ChannelErrors,
    clock: SharedClock,
}

impl SystemChannelSocketFactory {
    pub(crate) fn new(path: &'static str, errors: ChannelErrors) -> Self {
        Self { path, errors, clock: ContinuousRuntimeClock::shared() }
    }
}

#[async_trait]
impl ChannelSocketFactory for SystemChannelSocketFactory {
    async fn connect(&self, endpoint: &DaemonEndpoint) -> TrailClientResult<Arc<dyn ChannelSocket>> {
        let (endpoint, path) = (endpoint.clone(), self.path);
        let deadline = runtime_deadline(nanoseconds(CONNECT_TIMEOUT), self.clock.as_ref());
        let connecting = async move { connect_socket(&endpoint, path, MAXIMUM_TRANSPORT_BYTES).await };
        let failure = match with_runtime_deadline(deadline, self.clock.clone(), connecting).await {
            RuntimeDeadlineOutcome::Completed(Ok(socket)) => {
                return Ok(Arc::new(SystemChannelSocket::new(socket, self.errors, self.clock.clone())));
            }
            RuntimeDeadlineOutcome::Completed(Err(SocketConnectFailure::Status(status))) => {
                ChannelFailure::Handshake(status)
            }
            RuntimeDeadlineOutcome::Completed(Err(SocketConnectFailure::Transport(cause))) => {
                LOG.debug(
                    "A daemon channel did not connect.",
                    &[("path", LogValue::public(path)), ("cause", LogValue::private(&cause))],
                );
                ChannelFailure::Transport
            }
            RuntimeDeadlineOutcome::TimedOut => ChannelFailure::Transport,
        };
        Err((self.errors)(failure))
    }
}

fn nanoseconds(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}

struct SystemChannelSocket {
    sink: Arc<AsyncMutex<SplitSink<DaemonSocket, Message>>>,
    stream: AsyncMutex<SplitStream<DaemonSocket>>,
    closed: watch::Sender<bool>,
    errors: ChannelErrors,
    clock: SharedClock,
}

impl SystemChannelSocket {
    fn new(socket: DaemonSocket, errors: ChannelErrors, clock: SharedClock) -> Self {
        let (sink, stream) = socket.split();
        Self {
            sink: Arc::new(AsyncMutex::new(sink)),
            stream: AsyncMutex::new(stream),
            closed: watch::Sender::new(false),
            errors,
            clock,
        }
    }

    /// Returns once `close` was called.
    async fn closing(&self) {
        // The sender lives in `self`, so the wait cannot fail while it is borrowed.
        let _ = self.closed.subscribe().wait_for(|closed| *closed).await;
    }

    fn failed(&self, cause: &dyn std::fmt::Display) -> TrailClientError {
        LOG.debug("A daemon channel failed.", &[("cause", LogValue::private(cause.to_string()))]);
        (self.errors)(ChannelFailure::Transport)
    }
}

#[async_trait]
impl ChannelSocket for SystemChannelSocket {
    async fn send(&self, text: String) -> TrailClientResult<()> {
        tokio::select! {
            biased;
            () = self.closing() => Err((self.errors)(ChannelFailure::Closed)),
            sent = async { self.sink.lock().await.send(Message::text(text)).await } => {
                sent.map_err(|error| self.failed(&error))
            }
        }
    }

    async fn receive(&self) -> TrailClientResult<ChannelMessage> {
        let next = async {
            let mut stream = self.stream.lock().await;
            loop {
                return match stream.next().await {
                    Some(Ok(Message::Text(text))) => Ok(ChannelMessage::Text(text.as_str().to_owned())),
                    Some(Ok(Message::Binary(data))) => Ok(ChannelMessage::Binary(data.to_vec())),
                    Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => continue,
                    Some(Ok(Message::Close(_))) | None => Err(self.failed(&"the daemon closed the connection")),
                    Some(Err(error)) => Err(self.failed(&error)),
                };
            }
        };
        tokio::select! {
            biased;
            () = self.closing() => Err((self.errors)(ChannelFailure::Closed)),
            message = next => message,
        }
    }

    async fn close(&self) {
        if self.closed.send_replace(true) {
            return;
        }
        let sink = self.sink.clone();
        let deadline = runtime_deadline(nanoseconds(CLOSE_TIMEOUT), self.clock.as_ref());
        let closing = async move {
            let frame = CloseFrame { code: CloseCode::Normal, reason: Default::default() };
            sink.lock().await.send(Message::Close(Some(frame))).await
        };
        match with_runtime_deadline(deadline, self.clock.clone(), closing).await {
            RuntimeDeadlineOutcome::Completed(Ok(())) => {}
            RuntimeDeadlineOutcome::Completed(Err(error)) => {
                LOG.debug("The close frame was not sent.", &[("cause", LogValue::private(error.to_string()))])
            }
            RuntimeDeadlineOutcome::TimedOut => LOG.debug("The close frame timed out.", &[]),
        }
    }
}

type Failure = Arc<Mutex<Option<TrailClientError>>>;

fn locked(failure: &Failure) -> MutexGuard<'_, Option<TrailClientError>> {
    failure.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The events of one channel: each value, then at most one error, then the end. The error is kept
/// beside the buffer, so a full buffer never loses it.
#[derive(Debug)]
pub struct ChannelEvents<T> {
    values: EventStream<T>,
    failure: Failure,
}

impl<T> ChannelEvents<T> {
    /// The next event, or `None` once the channel ended. Safe to drop at any time.
    pub async fn next(&mut self) -> Option<TrailClientResult<T>> {
        std::future::poll_fn(|context| Pin::new(&mut *self).poll_next(context)).await
    }
}

impl<T> Stream for ChannelEvents<T> {
    type Item = TrailClientResult<T>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        match self.values.poll_next_unpin(context) {
            Poll::Ready(Some(value)) => Poll::Ready(Some(Ok(value))),
            Poll::Ready(None) => Poll::Ready(locked(&self.failure).take().map(Err)),
            Poll::Pending => Poll::Pending,
        }
    }
}

pub(crate) struct ChannelEventSender<T> {
    values: EventSender<T>,
    failure: Failure,
}

impl<T> ChannelEventSender<T> {
    pub(crate) fn send(&self, value: T) -> Yielded<T> {
        self.values.send(value)
    }

    pub(crate) fn finish(&self, result: Result<(), TrailClientError>) {
        if let Err(error) = result {
            *locked(&self.failure) = Some(error);
        }
        self.values.finish();
    }
}

pub(crate) fn channel_events<T>(buffering: Buffering) -> (ChannelEventSender<T>, ChannelEvents<T>) {
    let (values_sender, values) = event_stream(buffering);
    let failure = Failure::default();
    (ChannelEventSender { values: values_sender, failure: failure.clone() }, ChannelEvents { values, failure })
}

/// The JSON of `value`, or the channel's `internal` error with `message`.
pub(crate) fn encode<T: serde::Serialize>(value: &T, message: &str) -> TrailClientResult<String> {
    serde_json::to_string(value).map_err(|error| {
        LOG.debug("A channel message was not encoded.", &[("cause", LogValue::private(error.to_string()))]);
        TrailClientError::new(TrailClientErrorCode::Internal, message)
    })
}

/// `text` read as `T`; `None`, with the cause logged, when it is something else.
pub(crate) fn decode<T: DeserializeOwned>(text: &str) -> Option<T> {
    serde_json::from_str(text)
        .map_err(|error| {
            LOG.debug("A channel event was not read.", &[("cause", LogValue::private(error.to_string()))]);
        })
        .ok()
}

pub(crate) fn require_channel_identity(client_instance_id: &str, device_id: &str) -> TrailClientResult<()> {
    let empty = |message: &str, field: &str| {
        Err(TrailClientError::new(TrailClientErrorCode::InvalidArgument, message).detail("field", field))
    };
    if device_id.is_empty() {
        return empty("The device ID must not be empty.", "deviceId");
    }
    if client_instance_id.is_empty() {
        return empty("The client instance ID must not be empty.", "clientInstanceId");
    }
    Ok(())
}

pub(crate) fn require_resolved_device_id(device_id: &str, context: &str) -> TrailClientResult<()> {
    if device_id.is_empty() || device_id.len() > 1_024 || device_id != device_id.trim() {
        return Err(TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The daemon returned an invalid resolved device identity.",
        )
        .detail("context", context));
    }
    Ok(())
}

/// A failure of the client models, raised here as the client's own.
pub(crate) fn model_error(source: trail_client_models::TrailClientError) -> TrailClientError {
    let code = TrailClientErrorCode::from_raw(source.code.as_str()).unwrap_or(TrailClientErrorCode::Internal);
    let mut error = TrailClientError::new(code, source.message).retryable(source.retryable);
    for detail in source.details {
        error = error.detail(detail.key, detail.value);
    }
    error.correlation_id = source.correlation_id;
    error.causes = source.causes.iter().filter_map(|cause| TrailClientErrorCode::from_raw(cause.as_str())).collect();
    error
}

impl From<trail_client_models::TrailClientError> for TrailClientError {
    fn from(source: trail_client_models::TrailClientError) -> Self {
        model_error(source)
    }
}

pub(crate) fn new_request_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

#[cfg(test)]
pub(crate) mod fake {
    use std::collections::VecDeque;

    use super::*;

    #[derive(Default)]
    struct State {
        inbound: VecDeque<ChannelMessage>,
        sent: Vec<String>,
        closed: bool,
        closes: usize,
    }

    type Reply = Box<dyn Fn(&str, usize) -> Vec<ChannelMessage> + Send + Sync>;

    /// A socket a test feeds: queued messages, plus what `reply` answers to the nth text sent.
    pub(crate) struct FakeSocket {
        state: watch::Sender<State>,
        reply: Reply,
    }

    impl FakeSocket {
        pub(crate) fn new(inbound: Vec<ChannelMessage>) -> Arc<Self> {
            Self::replying(inbound, |_, _| Vec::new())
        }

        pub(crate) fn replying(
            inbound: Vec<ChannelMessage>,
            reply: impl Fn(&str, usize) -> Vec<ChannelMessage> + Send + Sync + 'static,
        ) -> Arc<Self> {
            let state = State { inbound: inbound.into(), ..State::default() };
            Arc::new(Self { state: watch::Sender::new(state), reply: Box::new(reply) })
        }

        pub(crate) fn sent(&self) -> Vec<serde_json::Value> {
            self.state.borrow().sent.iter().map(|text| serde_json::from_str(text).unwrap()).collect()
        }

        pub(crate) fn is_closed(&self) -> bool {
            self.state.borrow().closed
        }

        pub(crate) fn close_count(&self) -> usize {
            self.state.borrow().closes
        }

        pub(crate) async fn wait_until_sent(&self, count: usize) {
            self.state.subscribe().wait_for(|state| state.sent.len() >= count).await.unwrap();
        }

        pub(crate) async fn wait_until_closed(&self) {
            self.state.subscribe().wait_for(|state| state.closed).await.unwrap();
        }
    }

    fn cancelled() -> TrailClientError {
        TrailClientError::new(TrailClientErrorCode::Cancelled, "The fake socket is closed.")
    }

    #[async_trait]
    impl ChannelSocket for FakeSocket {
        async fn send(&self, text: String) -> TrailClientResult<()> {
            if self.is_closed() {
                return Err(cancelled());
            }
            let replies = (self.reply)(&text, self.state.borrow().sent.len() + 1);
            self.state.send_modify(|state| {
                state.sent.push(text);
                state.inbound.extend(replies);
            });
            Ok(())
        }

        async fn receive(&self) -> TrailClientResult<ChannelMessage> {
            let mut changes = self.state.subscribe();
            changes.wait_for(|state| state.closed || !state.inbound.is_empty()).await.unwrap();
            let mut next = None;
            self.state.send_modify(|state| {
                if !state.closed {
                    next = state.inbound.pop_front();
                }
            });
            next.ok_or_else(cancelled)
        }

        async fn close(&self) {
            self.state.send_modify(|state| {
                if !state.closed {
                    state.closed = true;
                    state.closes += 1;
                }
            });
        }
    }

    pub(crate) struct FakeSocketFactory(pub(crate) Arc<FakeSocket>);

    #[async_trait]
    impl ChannelSocketFactory for FakeSocketFactory {
        async fn connect(&self, _endpoint: &DaemonEndpoint) -> TrailClientResult<Arc<dyn ChannelSocket>> {
            Ok(self.0.clone())
        }
    }

    pub(crate) fn endpoint(daemon_boot_id: &str, protocol_version: trail_api::ProtocolVersion) -> DaemonEndpoint {
        DaemonEndpoint {
            base_url: "http://127.0.0.1:19420".to_owned(),
            canonical_host: "127.0.0.1:19420".to_owned(),
            bearer_token: "token".to_owned(),
            daemon_boot_id: daemon_boot_id.to_owned(),
            process_id: 42,
            protocol_version,
            client_name: None,
        }
    }
}
