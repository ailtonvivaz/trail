use crate::log::LOG;
use crate::react_native_models::MetroTarget;
use crate::urls;
use async_trait::async_trait;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::oneshot;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::http::header::ORIGIN;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::{CloseFrame, WebSocketConfig};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};
use trail_base::{
    Buffering, ContinuousRuntimeClock, EventSender, EventStream, OnDrop, OwnedTask, SharedClock, event_stream,
};
use trail_logging::LogValue;

/// The socket closed with a WebSocket close frame (code and reason as the peer sent them).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CdpTransportClosed {
    pub code: u16,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CdpTransportError {
    Closed(CdpTransportClosed),
    Failed(String),
}

impl fmt::Display for CdpTransportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Closed(closed) => write!(f, "socket closed {}: {}", closed.code, closed.reason),
            Self::Failed(reason) => f.write_str(reason),
        }
    }
}

impl std::error::Error for CdpTransportError {}

/// One text WebSocket, abstracted so the CDP session is testable without a server.
#[async_trait]
pub trait CdpTransport: Send + Sync {
    async fn send(&self, text: String) -> Result<(), CdpTransportError>;
    /// Next text frame; fails when the socket closes.
    async fn receive(&self) -> Result<String, CdpTransportError>;
    async fn close(&self);
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CdpError {
    /// The target answered with a CDP error (e.g. `Unsupported method`).
    Remote {
        code: i64,
        message: String,
    },
    /// The socket closed before an answer arrived (app killed, Metro restarted, origin rejected).
    Closed(String),
    TimedOut {
        method: String,
    },
    Malformed(String),
}

impl fmt::Display for CdpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Remote { code, message } => write!(f, "CDP error {code}: {message}"),
            Self::Closed(reason) => write!(f, "CDP session closed: {reason}"),
            Self::TimedOut { method } => write!(f, "CDP call timed out: {method}"),
            Self::Malformed(what) => write!(f, "Malformed CDP value: {what}"),
        }
    }
}

impl std::error::Error for CdpError {}

/// Why a debugger session ended.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CdpCloseCause {
    /// Another debugger took the app: a React Native that allows one debugger at a time closes the
    /// older session with `[NEW_DEBUGGER_OPENED]`. Reconnecting would take the app back from it.
    Displaced(String),
    /// The socket ended for any other reason (app killed, Metro restarted, network).
    Ended(String),
    /// Trail closed it.
    ClosedByTrail,
}

/// A CDP event as the target pushed it; `params` stays raw JSON for the consumer to decode.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CdpEvent {
    pub method: String,
    pub params: Arc<str>,
    /// Position among this session's events, from 1. Compare with
    /// `CdpSession::call_marking_events` to tell events a domain replayed while enabling from the
    /// ones that came after.
    pub sequence: usize,
}

/// What a reader of a debugger session needs, whether it owns the socket (`CdpConnection`) or
/// shares one (`CdpSessionLease`). Readers close what they are given; closing a lease only gives
/// the shared session back.
#[async_trait]
pub trait CdpSession: Send + Sync {
    async fn start(&self);

    /// Calls `method` and returns the raw `result`, plus how many events this session had
    /// received when the answer came. A domain that replays its buffer on `enable` (Runtime's
    /// console) sends the replay before answering, so events numbered up to that count are the
    /// replay.
    async fn call_marking_events(&self, method: &str, params: Value) -> Result<(Value, usize), CdpError>;

    /// The events pushed from now on, for one reader; several readers each get every event (Logs,
    /// Network and Components share one session). The stream finishes when the session ends.
    async fn subscribe(&self, buffering_newest: usize) -> EventStream<CdpEvent>;

    async fn close(&self);

    async fn call(&self, method: &str, params: Value) -> Result<Value, CdpError> {
        Ok(self.call_marking_events(method, params).await?.0)
    }
}

/// The buffer of a reader that names none.
pub const CDP_EVENT_BUFFER: usize = 4_096;

#[derive(Default)]
struct State {
    next_id: i64,
    pending: HashMap<i64, oneshot::Sender<Result<Value, CdpError>>>,
    receive_task: Option<OwnedTask<()>>,
    closed_reason: Option<String>,
    close_cause: Option<CdpCloseCause>,
    event_count: usize,
    events_before_answer: HashMap<i64, usize>,
    subscribers: HashMap<u64, EventSender<CdpEvent>>,
    next_subscriber_id: u64,
}

struct Inner {
    transport: Arc<dyn CdpTransport>,
    call_timeout: Duration,
    clock: SharedClock,
    state: Mutex<State>,
}

/// A debugger session on one React Native target, through Metro's inspector proxy.
///
/// Requests are matched to answers by `id`; everything else is an event. When the socket ends,
/// pending calls fail with `Closed` and the event streams finish, so owners can reconnect.
#[derive(Clone)]
pub struct CdpConnection(Arc<Inner>);

impl CdpConnection {
    pub const CALL_TIMEOUT: Duration = Duration::from_secs(5);

    pub fn new(transport: Arc<dyn CdpTransport>) -> Self {
        Self::with_timeout(transport, Self::CALL_TIMEOUT, ContinuousRuntimeClock::shared())
    }

    pub fn with_timeout(transport: Arc<dyn CdpTransport>, call_timeout: Duration, clock: SharedClock) -> Self {
        Self(Arc::new(Inner { transport, call_timeout, clock, state: Mutex::default() }))
    }

    /// Opens a session on `target` with the `Origin` Metro expects.
    pub fn open(target: &MetroTarget, origin: &str) -> Result<Self, CdpError> {
        if urls::parse(&target.web_socket_debugger_url).is_none() {
            return Err(CdpError::Malformed("webSocketDebuggerUrl".into()));
        }
        Ok(Self::new(Arc::new(WebSocketCdpTransport::new(&target.web_socket_debugger_url, origin))))
    }

    /// `subscribe` plus how many events the connection had counted at that instant, atomically:
    /// the stream carries exactly the events numbered above that count.
    pub(crate) fn subscribe_counting_events(&self, limit: usize) -> (EventStream<CdpEvent>, usize) {
        let (sender, stream) = event_stream(Buffering::Newest(limit));
        let (id, baseline) = {
            let mut state = self.0.lock();
            if state.closed_reason.is_some() {
                sender.finish();
                return (stream, state.event_count);
            }
            state.next_subscriber_id += 1;
            let id = state.next_subscriber_id;
            state.subscribers.insert(id, sender.clone());
            (id, state.event_count)
        };
        let inner = Arc::downgrade(&self.0);
        sender.on_termination(move |_| {
            if let Some(inner) = inner.upgrade() {
                // The sender this removes is dropped after the lock: dropping it touches the stream.
                let removed = inner.lock().subscribers.remove(&id);
                drop(removed);
            }
        });
        (stream, baseline)
    }

    /// Why the session ended, once it has.
    pub fn close_cause(&self) -> Option<CdpCloseCause> {
        self.0.lock().close_cause.clone()
    }

    pub fn is_closed(&self) -> bool {
        self.0.lock().closed_reason.is_some()
    }

    async fn send(&self, method: &str, params: Value) -> Result<(i64, Value), CdpError> {
        if let Some(reason) = &self.0.lock().closed_reason {
            return Err(CdpError::Closed(reason.clone()));
        }
        self.start_receiving();
        let (sender, receiver) = oneshot::channel();
        let id = {
            let mut state = self.0.lock();
            if let Some(reason) = &state.closed_reason {
                return Err(CdpError::Closed(reason.clone()));
            }
            state.next_id += 1;
            let id = state.next_id;
            state.pending.insert(id, sender);
            id
        };
        // A caller that goes away leaves nothing behind.
        let abandoned = {
            let inner = self.0.clone();
            OnDrop::new(move || inner.forget(id))
        };
        let message = json!({ "id": id, "method": method, "params": params }).to_string();
        let inner = self.0.clone();
        tokio::spawn(async move {
            if let Err(error) = inner.transport.send(message).await {
                inner.fail(id, CdpError::Closed(format!("send failed: {error}")));
            }
        });
        let answered = tokio::select! {
            biased;
            answer = receiver => answer,
            () = self.0.clock.sleep_for(self.0.call_timeout) => {
                self.0.forget(id);
                return Err(CdpError::TimedOut { method: method.to_owned() });
            }
        };
        abandoned.disarm();
        match answered {
            Ok(result) => Ok((id, result?)),
            Err(_) => Err(CdpError::Closed("the session was dropped".into())),
        }
    }

    fn start_receiving(&self) {
        let mut state = self.0.lock();
        if state.receive_task.is_none() {
            state.receive_task =
                Some(OwnedTask::spawn(receive_loop(Arc::downgrade(&self.0), self.0.transport.clone())));
        }
    }
}

#[async_trait]
impl CdpSession for CdpConnection {
    async fn start(&self) {
        self.start_receiving();
    }

    async fn call_marking_events(&self, method: &str, params: Value) -> Result<(Value, usize), CdpError> {
        let (id, result) = self.send(method, params).await?;
        let mut state = self.0.lock();
        let count = state.event_count;
        Ok((result, state.events_before_answer.remove(&id).unwrap_or(count)))
    }

    async fn subscribe(&self, buffering_newest: usize) -> EventStream<CdpEvent> {
        self.subscribe_counting_events(buffering_newest).0
    }

    async fn close(&self) {
        // Recorded first: the socket's own end must not be read as why the session ended.
        self.0.finish("closed by Trail".into(), CdpCloseCause::ClosedByTrail);
        self.0.transport.close().await;
        let task = self.0.lock().receive_task.take();
        drop(task);
    }
}

async fn receive_loop(inner: Weak<Inner>, transport: Arc<dyn CdpTransport>) {
    loop {
        let received = transport.receive().await;
        let Some(inner) = inner.upgrade() else { return };
        match received {
            Ok(text) => inner.handle(&text),
            Err(CdpTransportError::Closed(closed)) => {
                let reason = format!("socket closed {}: {}", closed.code, closed.reason);
                let cause = if closed.reason.contains("NEW_DEBUGGER_OPENED") {
                    CdpCloseCause::Displaced(closed.reason)
                } else {
                    CdpCloseCause::Ended(reason.clone())
                };
                inner.finish(reason, cause);
                return;
            }
            Err(error) => {
                let reason = format!("socket ended: {error}");
                inner.finish(reason.clone(), CdpCloseCause::Ended(reason));
                return;
            }
        }
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every change is complete under one lock, so a panic cannot leave it half changed.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn handle(&self, text: &str) {
        let object = match serde_json::from_str::<Value>(text) {
            Ok(Value::Object(object)) => object,
            _ => {
                LOG.debug("Dropped a CDP frame that is not a JSON object", &[]);
                return;
            }
        };
        if let Some(id) = object.get("id").and_then(Value::as_i64) {
            let mut state = self.lock();
            let Some(waiting) = state.pending.remove(&id) else { return };
            let answer = match object.get("error").and_then(Value::as_object) {
                Some(error) => Err(CdpError::Remote {
                    code: error.get("code").and_then(Value::as_i64).unwrap_or(0),
                    message: error.get("message").and_then(Value::as_str).unwrap_or("").to_owned(),
                }),
                None => {
                    let count = state.event_count;
                    state.events_before_answer.insert(id, count);
                    Ok(object.get("result").cloned().unwrap_or_else(|| json!({})))
                }
            };
            // A caller that left removed itself; one leaving right now just drops the answer.
            let _ = waiting.send(answer);
        } else if let Some(method) = object.get("method").and_then(Value::as_str) {
            let params: Arc<str> = object.get("params").map_or_else(|| "{}".into(), |params| params.to_string().into());
            let (event, subscribers) = {
                let mut state = self.lock();
                state.event_count += 1;
                let event = CdpEvent { method: method.to_owned(), params, sequence: state.event_count };
                (event, state.subscribers.values().cloned().collect::<Vec<_>>())
            };
            for subscriber in subscribers {
                subscriber.send(event.clone());
            }
        }
    }

    fn forget(&self, id: i64) {
        let mut state = self.lock();
        state.events_before_answer.remove(&id);
        state.pending.remove(&id);
    }

    fn fail(&self, id: i64, error: CdpError) {
        let waiting = {
            let mut state = self.lock();
            state.events_before_answer.remove(&id);
            state.pending.remove(&id)
        };
        if let Some(waiting) = waiting {
            // The caller may have left meanwhile.
            let _ = waiting.send(Err(error));
        }
    }

    fn finish(&self, reason: String, cause: CdpCloseCause) {
        let (pending, subscribers) = {
            let mut state = self.lock();
            if state.closed_reason.is_some() {
                return;
            }
            state.closed_reason = Some(reason.clone());
            state.close_cause = Some(cause);
            (std::mem::take(&mut state.pending), std::mem::take(&mut state.subscribers))
        };
        LOG.debug("CDP session finished", &[("reason", LogValue::private(&reason))]);
        for waiting in pending.into_values() {
            // The caller may have left meanwhile.
            let _ = waiting.send(Err(CdpError::Closed(reason.clone())));
        }
        for subscriber in subscribers.into_values() {
            subscriber.finish();
        }
    }
}

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct Halves {
    sink: tokio::sync::Mutex<SplitSink<Socket, Message>>,
    stream: tokio::sync::Mutex<SplitStream<Socket>>,
}

/// A WebSocket with the `Origin` header Metro checks and no system proxy. It connects on first
/// use.
pub struct WebSocketCdpTransport {
    url: String,
    origin: String,
    socket: tokio::sync::OnceCell<Result<Halves, CdpTransportError>>,
}

impl WebSocketCdpTransport {
    /// Heap snapshots and bodies arrive as large frames.
    const MAXIMUM_MESSAGE_BYTES: usize = 64 * 1_024 * 1_024;

    pub fn new(url: &str, origin: &str) -> Self {
        Self { url: url.to_owned(), origin: origin.to_owned(), socket: tokio::sync::OnceCell::new() }
    }

    async fn socket(&self) -> Result<&Halves, CdpTransportError> {
        self.socket.get_or_init(|| self.connect()).await.as_ref().map_err(Clone::clone)
    }

    async fn connect(&self) -> Result<Halves, CdpTransportError> {
        let failed = |error: &dyn fmt::Display| CdpTransportError::Failed(error.to_string());
        let mut request = self.url.as_str().into_client_request().map_err(|error| failed(&error))?;
        let origin = HeaderValue::from_str(&self.origin).map_err(|error| failed(&error))?;
        request.headers_mut().insert(ORIGIN, origin);
        let config = WebSocketConfig::default()
            .max_message_size(Some(Self::MAXIMUM_MESSAGE_BYTES))
            .max_frame_size(Some(Self::MAXIMUM_MESSAGE_BYTES));
        let (socket, _) = tokio_tungstenite::connect_async_with_config(request, Some(config), false)
            .await
            .map_err(|error| failed(&error))?;
        let (sink, stream) = socket.split();
        Ok(Halves { sink: tokio::sync::Mutex::new(sink), stream: tokio::sync::Mutex::new(stream) })
    }
}

#[async_trait]
impl CdpTransport for WebSocketCdpTransport {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let socket = self.socket().await?;
        let sent = socket.sink.lock().await.send(Message::text(text)).await;
        sent.map_err(|error| CdpTransportError::Failed(error.to_string()))
    }

    async fn receive(&self) -> Result<String, CdpTransportError> {
        let mut stream = self.socket().await?.stream.lock().await;
        loop {
            match stream.next().await {
                Some(Ok(Message::Text(text))) => return Ok(text.as_str().to_owned()),
                Some(Ok(Message::Binary(data))) => return Ok(String::from_utf8_lossy(&data).into_owned()),
                Some(Ok(Message::Close(frame))) => {
                    // A close frame from the peer carries why (React Native names the debugger that
                    // took over).
                    return Err(CdpTransportError::Closed(frame.map_or_else(
                        || CdpTransportClosed { code: 1005, reason: String::new() },
                        |frame| CdpTransportClosed {
                            code: frame.code.into(),
                            reason: frame.reason.as_str().to_owned(),
                        },
                    )));
                }
                // Pings are answered by the library as the stream is read.
                Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => {}
                Some(Err(error)) => return Err(CdpTransportError::Failed(error.to_string())),
                None => return Err(CdpTransportError::Failed("the connection was lost".into())),
            }
        }
    }

    async fn close(&self) {
        let Some(Ok(socket)) = self.socket.get() else { return };
        let frame = CloseFrame { code: CloseCode::Normal, reason: "".into() };
        if let Err(error) = socket.sink.lock().await.send(Message::Close(Some(frame))).await {
            LOG.debug("CDP close frame not sent", &[("cause", LogValue::private(&error))]);
        }
    }
}
