//! One private-protocol channel to a Runner generation.
//!
//! A single reader task owns the socket's inbound side from the first receive on: it splits the
//! Runner's unsolicited pushes from responses, which wait in order for `receive_body`. So a push
//! that lands between two exchanges is seen at once, and a receive the caller abandoned never leaves
//! half a frame in the socket.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::sync::mpsc;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, RuntimeClock, TrailError, TrailErrorCode, event_stream};
use trail_runtime::{CleanupFailure, SessionSetupFailure, SessionTeardownReport};

use crate::error::{AndroidRunnerError, RunnerResult, cancelled_error};
use crate::forward::{AndroidRunnerForwardControlling, AndroidRunnerForwardLease};
use crate::memoized_task::MemoizedTeardown;
use crate::protocol::{AndroidRunnerPrivateProtocol as Protocol, AndroidRunnerPush};
use crate::socket::{AndroidRunnerSocket, AndroidRunnerSocketConnecting};
use crate::timeout::with_android_runner_timeout;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidRunnerTransportError {
    InvalidConfiguration { field: &'static str },
    ForwardFailed,
    InvalidForwardPort,
    ConnectionFailed,
    ConnectionClosed,
    InboundBufferExceeded,
    MalformedSocketRead,
    TeardownUnproven,
}

impl fmt::Display for AndroidRunnerTransportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfiguration { field } => {
                write!(f, "The Android Runner transport configuration is invalid: {field}.")
            }
            Self::ForwardFailed => f.write_str("The ADB forward for the Android Runner could not be established."),
            Self::InvalidForwardPort => {
                f.write_str("ADB returned an invalid local port for the Android Runner forward.")
            }
            Self::ConnectionFailed => f.write_str("The Android Runner TCP connection could not be established."),
            Self::ConnectionClosed => f.write_str("The Android Runner TCP connection closed unexpectedly."),
            Self::InboundBufferExceeded => {
                f.write_str("The Android Runner TCP connection exceeded its bounded inbound buffer.")
            }
            Self::MalformedSocketRead => f.write_str("The Android Runner socket returned an invalid read."),
            Self::TeardownUnproven => {
                f.write_str("The Android Runner transport teardown could not prove resource absence.")
            }
        }
    }
}

impl std::error::Error for AndroidRunnerTransportError {}

impl AndroidRunnerTransportError {
    pub fn trail_error(&self) -> TrailError {
        let message = self.to_string();
        match self {
            Self::InvalidConfiguration { .. } | Self::InvalidForwardPort | Self::MalformedSocketRead => {
                TrailError::new(TrailErrorCode::InvalidArgument, message)
            }
            Self::ForwardFailed => {
                TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
            }
            Self::ConnectionFailed | Self::ConnectionClosed | Self::InboundBufferExceeded => {
                TrailError::new(TrailErrorCode::RunnerUnavailable, message).retryable(true)
            }
            Self::TeardownUnproven => TrailError::new(TrailErrorCode::Internal, message),
        }
    }
}

/// Fans each push out to its listeners, latest-only per listener. Every stream ends with the channel.
#[derive(Default)]
struct PushSignals(Arc<Mutex<PushState>>);

#[derive(Default)]
struct PushState {
    next_id: u64,
    listeners: Vec<(u64, AndroidRunnerPush, EventSender<()>)>,
    finished: bool,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl PushSignals {
    fn changes(&self, push: AndroidRunnerPush) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = lock(&self.0);
            if state.finished {
                None
            } else {
                state.next_id += 1;
                let id = state.next_id;
                state.listeners.push((id, push, sender.clone()));
                Some(id)
            }
        };
        let Some(id) = id else {
            sender.finish();
            return stream;
        };
        let state = Arc::downgrade(&self.0);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                // Dropped after the lock: dropping a sender touches its stream.
                let removed = {
                    let mut state = lock(&state);
                    let index = state.listeners.iter().position(|(listener, _, _)| *listener == id);
                    index.map(|index| state.listeners.remove(index))
                };
                drop(removed);
            }
        });
        stream
    }

    fn notify(&self, push: AndroidRunnerPush) {
        let listeners: Vec<EventSender<()>> = lock(&self.0)
            .listeners
            .iter()
            .filter(|(_, listened, _)| *listened == push)
            .map(|(_, _, sender)| sender.clone())
            .collect();
        for listener in listeners {
            listener.send(());
        }
    }

    fn finish(&self) {
        let listeners = {
            let mut state = lock(&self.0);
            state.finished = true;
            std::mem::take(&mut state.listeners)
        };
        for (_, _, listener) in listeners {
            listener.finish();
        }
    }
}

/// Where the reader task puts what it takes off the socket.
struct Inbound {
    sender: Option<mpsc::UnboundedSender<Vec<u8>>>,
    /// Why no frame comes anymore; the first reason stays.
    terminal: Option<AndroidRunnerError>,
    reader: Option<OwnedTask<()>>,
    close: Option<MemoizedTeardown>,
}

struct Shared {
    socket: Arc<dyn AndroidRunnerSocket>,
    forward_controller: Arc<dyn AndroidRunnerForwardControlling>,
    forward_lease: AndroidRunnerForwardLease,
    teardown_timeout: Duration,
    inbound: Mutex<Inbound>,
    pushes: PushSignals,
}

impl Shared {
    fn finish_frames(&self, reason: AndroidRunnerError) {
        let mut inbound = lock(&self.inbound);
        inbound.terminal.get_or_insert(reason);
        inbound.sender = None;
    }

    async fn close_resources(&self) -> SessionTeardownReport {
        let mut failures = Vec::new();
        let socket_absence_proven = match self.socket.close().await {
            Ok(()) => true,
            Err(_) => {
                failures.push(CleanupFailure::new(
                    "android-runner-tcp-connection",
                    TrailErrorCode::RunnerUnavailable,
                    "The Android Runner TCP connection could not be closed.",
                ));
                false
            }
        };
        let forward = self.forward_controller.close(&self.forward_lease, self.teardown_timeout).await;
        failures.extend(forward.failures);
        SessionTeardownReport::new(socket_absence_proven && forward.resource_absence_proven, failures)
    }
}

pub struct AndroidRunnerTransport {
    shared: Arc<Shared>,
    responses: tokio::sync::Mutex<mpsc::UnboundedReceiver<Vec<u8>>>,
}

impl AndroidRunnerTransport {
    pub async fn open(
        serial: &str,
        guest_port: u16,
        forward_controller: Arc<dyn AndroidRunnerForwardControlling>,
        socket_connector: Arc<dyn AndroidRunnerSocketConnecting>,
        timeout: Duration,
        clock: &dyn RuntimeClock,
    ) -> Result<Self, AndroidRunnerTransportOpenError> {
        if timeout.is_zero() {
            return Err(AndroidRunnerTransportOpenError::Refused(
                AndroidRunnerTransportError::InvalidConfiguration { field: "timeoutNanoseconds" }.into(),
            ));
        }
        let lease = forward_controller
            .open(serial, guest_port, timeout)
            .await
            .map_err(AndroidRunnerTransportOpenError::Refused)?;
        // A caller that goes away during the connect must not leave the forward behind.
        let mut pending = PendingForward(Some((forward_controller.clone(), lease.clone(), timeout)));
        let connected = with_android_runner_timeout(timeout, "android-runner-connect", clock, async {
            Ok(socket_connector.connect("127.0.0.1", lease.local_port).await?)
        })
        .await;
        match connected {
            Ok(socket) => {
                pending.0 = None;
                Ok(Self::new(socket, forward_controller, lease, timeout))
            }
            Err(error) => {
                pending.0 = None;
                let report = forward_controller.close(&lease, timeout).await;
                Err(AndroidRunnerTransportOpenError::Setup(SessionSetupFailure {
                    error: match &error {
                        AndroidRunnerError::Gate(_) => cancelled_error("android-runner-connect"),
                        other => other.trail_error(),
                    },
                    resource_absence_proven: report.resource_absence_proven,
                }))
            }
        }
    }

    /// Over an already connected socket. Production opens through ADB and a loopback connector.
    pub fn new(
        socket: Arc<dyn AndroidRunnerSocket>,
        forward_controller: Arc<dyn AndroidRunnerForwardControlling>,
        forward_lease: AndroidRunnerForwardLease,
        teardown_timeout: Duration,
    ) -> Self {
        let (sender, receiver) = mpsc::unbounded_channel();
        Self {
            shared: Arc::new(Shared {
                socket,
                forward_controller,
                forward_lease,
                teardown_timeout,
                inbound: Mutex::new(Inbound { sender: Some(sender), terminal: None, reader: None, close: None }),
                pushes: PushSignals::default(),
            }),
            responses: tokio::sync::Mutex::new(receiver),
        }
    }

    pub(crate) async fn send_body(&self, body: &[u8], maximum_body_size: usize) -> RunnerResult<()> {
        self.require_open()?;
        let frame = Protocol::frame(body, maximum_body_size)?;
        self.shared.socket.write(&frame).await.map_err(|_| AndroidRunnerTransportError::ConnectionClosed)?;
        Ok(())
    }

    /// One bounded response. Control uses the small bound; Perception and Runner-hosted tool
    /// payloads pass the large one.
    pub(crate) async fn receive_body(&self, maximum_body_size: usize) -> RunnerResult<Vec<u8>> {
        self.require_open()?;
        self.start_reader();
        let body = self.responses.lock().await.recv().await;
        let Some(body) = body else {
            let terminal = lock(&self.shared.inbound).terminal.clone();
            return Err(terminal.unwrap_or_else(|| AndroidRunnerTransportError::ConnectionClosed.into()));
        };
        Protocol::require_body_size(body.len(), maximum_body_size)?;
        Ok(body)
    }

    /// A signal each time the Runner sends `push`; it ends with the channel. The Runner pushes only
    /// after the push's subscribe.
    pub(crate) fn pushes(&self, push: AndroidRunnerPush) -> EventStream<()> {
        self.start_reader();
        self.shared.pushes.changes(push)
    }

    fn start_reader(&self) {
        let mut inbound = lock(&self.shared.inbound);
        if inbound.reader.is_some() || inbound.close.is_some() {
            return;
        }
        let Some(sender) = inbound.sender.take() else { return };
        // Not the whole `Shared`: it owns this task, which must not keep itself alive.
        let socket = self.shared.socket.clone();
        let shared = Arc::downgrade(&self.shared);
        inbound.reader = Some(OwnedTask::spawn(async move {
            let reason = loop {
                match read_frame(socket.as_ref()).await {
                    Ok(body) => match Protocol::push(&body) {
                        Some(push) => {
                            let Some(shared) = shared.upgrade() else { return };
                            shared.pushes.notify(push);
                        }
                        // Nobody receives anymore once the transport is gone.
                        None => {
                            if sender.send(body).is_err() {
                                return;
                            }
                        }
                    },
                    Err(error) => break error,
                }
            };
            if let Some(shared) = shared.upgrade() {
                shared.finish_frames(reason);
                drop(sender);
                shared.pushes.finish();
            }
        }));
    }

    /// Starts the teardown if nothing has yet. No byte is sent after this returns.
    pub(crate) fn begin_close(&self) -> impl Future<Output = SessionTeardownReport> + Send + use<> {
        let mut inbound = lock(&self.shared.inbound);
        inbound.terminal.get_or_insert_with(|| AndroidRunnerTransportError::ConnectionClosed.into());
        inbound.sender = None;
        let reader = inbound.reader.take();
        self.shared.pushes.finish();
        let shared = self.shared.clone();
        let report = inbound
            .close
            .get_or_insert_with(|| {
                MemoizedTeardown::start(async move {
                    if let Some(reader) = reader {
                        reader.cancel();
                        // Waits for the reader to let go of the socket.
                        reader.value().await;
                    }
                    shared.close_resources().await
                })
            })
            .report();
        report
    }

    pub async fn close(&self) -> SessionTeardownReport {
        self.begin_close().await
    }

    /// Re-probes teardown after an earlier uncertain result; it never reopens the channel.
    pub async fn recover_absence(&self) -> SessionTeardownReport {
        let shared = self.shared.clone();
        MemoizedTeardown::start(async move { shared.close_resources().await }).report().await
    }

    fn require_open(&self) -> Result<(), AndroidRunnerTransportError> {
        if lock(&self.shared.inbound).close.is_some() {
            return Err(AndroidRunnerTransportError::ConnectionClosed);
        }
        Ok(())
    }
}

/// A channel dropped without being closed closes itself.
impl Drop for AndroidRunnerTransport {
    fn drop(&mut self) {
        if tokio::runtime::Handle::try_current().is_ok() {
            // The teardown runs in its own task whether or not its report is read.
            drop(self.begin_close());
        }
    }
}

/// Removes a forward whose transport was never built.
struct PendingForward(Option<(Arc<dyn AndroidRunnerForwardControlling>, AndroidRunnerForwardLease, Duration)>);

impl Drop for PendingForward {
    fn drop(&mut self) {
        if let Some((controller, lease, timeout)) = self.0.take()
            && let Ok(runtime) = tokio::runtime::Handle::try_current()
        {
            runtime.spawn(async move {
                controller.close(&lease, timeout).await;
            });
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum AndroidRunnerTransportOpenError {
    /// Nothing was opened.
    Refused(AndroidRunnerError),
    /// The forward existed and was removed, as far as `resource_absence_proven` says.
    Setup(SessionSetupFailure),
}

async fn read_exactly(socket: &dyn AndroidRunnerSocket, count: usize) -> RunnerResult<Vec<u8>> {
    let mut result = Vec::with_capacity(count);
    while result.len() < count {
        let chunk = socket
            .read(count - result.len())
            .await
            .map_err(|_| AndroidRunnerTransportError::ConnectionClosed)?;
        if chunk.is_empty() {
            return Err(AndroidRunnerTransportError::ConnectionClosed.into());
        }
        if chunk.len() > count - result.len() {
            return Err(AndroidRunnerTransportError::MalformedSocketRead.into());
        }
        result.extend_from_slice(&chunk);
    }
    Ok(result)
}

async fn read_frame(socket: &dyn AndroidRunnerSocket) -> RunnerResult<Vec<u8>> {
    let header = read_exactly(socket, 4).await?;
    // The largest body any response may have (Perception and Tools share it).
    let length = Protocol::decode_frame_length(&header, Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE)?;
    read_exactly(socket, length).await
}
