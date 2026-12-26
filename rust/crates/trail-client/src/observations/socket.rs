//! The WebSocket under the observation channel, behind a trait so the connection can be driven
//! without a daemon.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt as _, StreamExt as _};
use tokio::sync::{Mutex, watch};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use trail_logging::{Area, LogValue, Logger};

use crate::wire::{DaemonSocket, SocketConnectFailure, connect_socket};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "observation-socket");

/// The largest message the daemon sends on the channel (`observe.welcome` limits
/// `maximumServerMessageBytes`): a large state value, such as an accessibility tree, comes whole.
pub(super) const MAXIMUM_SERVER_MESSAGE_BYTES: usize = 16 * 1_024 * 1_024;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ObservationSocketMessage {
    Text(String),
    Binary(Vec<u8>),
}

#[async_trait]
pub trait ObservationSocket: Send + Sync {
    async fn send(&self, text: String) -> TrailClientResult<()>;
    async fn receive(&self) -> TrailClientResult<ObservationSocketMessage>;
    /// Ends the socket; a pending `receive` fails.
    async fn close(&self);
}

#[async_trait]
pub trait ObservationSocketFactory: Send + Sync {
    async fn connect(&self, endpoint: &DaemonEndpoint, path: &str) -> TrailClientResult<Arc<dyn ObservationSocket>>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemObservationSocketFactory;

#[async_trait]
impl ObservationSocketFactory for SystemObservationSocketFactory {
    async fn connect(&self, endpoint: &DaemonEndpoint, path: &str) -> TrailClientResult<Arc<dyn ObservationSocket>> {
        let upgrade = connect_socket(endpoint, path, MAXIMUM_SERVER_MESSAGE_BYTES);
        match tokio::time::timeout(CONNECT_TIMEOUT, upgrade).await {
            Ok(Ok(socket)) => Ok(Arc::new(SystemObservationSocket::new(socket))),
            Ok(Err(failure)) => Err(connect_failure(&failure)),
            Err(elapsed) => {
                LOG.debug("The observation upgrade timed out.", &[("errorType", LogValue::error_type(&elapsed))]);
                Err(transport_failed())
            }
        }
    }
}

pub(super) fn connect_failure(failure: &SocketConnectFailure) -> TrailClientError {
    let error = TrailClientError::new;
    match failure {
        SocketConnectFailure::Status(401) => {
            error(TrailClientErrorCode::Unauthenticated, "The daemon rejected the current credential.")
        }
        SocketConnectFailure::Status(403) => {
            error(TrailClientErrorCode::Forbidden, "The daemon refused the observation connection.")
        }
        SocketConnectFailure::Status(400..=499) => {
            error(TrailClientErrorCode::ProtocolMismatch, "The daemon rejected the observation handshake.")
        }
        SocketConnectFailure::Status(500..=599) => {
            error(TrailClientErrorCode::DaemonUnavailable, "The daemon could not accept the observation connection.")
                .retryable(true)
        }
        SocketConnectFailure::Status(_) => transport_failed(),
        SocketConnectFailure::Transport(cause) => {
            LOG.debug("The observation upgrade failed.", &[("cause", LogValue::private(cause))]);
            transport_failed()
        }
    }
}

fn transport_failed() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The observation transport failed.").retryable(true)
}

fn cancelled() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Cancelled, "The observation was cancelled.")
}

/// Reading and writing have their own locks, so a send never waits for a pending receive.
struct SystemObservationSocket {
    sink: Mutex<SplitSink<DaemonSocket, Message>>,
    stream: Mutex<SplitStream<DaemonSocket>>,
    closed: watch::Sender<bool>,
}

impl SystemObservationSocket {
    fn new(socket: DaemonSocket) -> Self {
        let (sink, stream) = socket.split();
        Self { sink: Mutex::new(sink), stream: Mutex::new(stream), closed: watch::Sender::new(false) }
    }

    fn is_closed(&self) -> bool {
        *self.closed.borrow()
    }

    async fn next_message(&self) -> TrailClientResult<ObservationSocketMessage> {
        let mut stream = self.stream.lock().await;
        loop {
            match stream.next().await {
                Some(Ok(Message::Text(text))) => return Ok(ObservationSocketMessage::Text(text.as_str().to_owned())),
                Some(Ok(Message::Binary(data))) => return Ok(ObservationSocketMessage::Binary(data.to_vec())),
                Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => {}
                Some(Ok(Message::Close(_))) | None => return Err(transport_failed()),
                Some(Err(error)) => {
                    LOG.debug("The observation read failed.", &[("cause", LogValue::private(&error))]);
                    return Err(transport_failed());
                }
            }
        }
    }
}

#[async_trait]
impl ObservationSocket for SystemObservationSocket {
    async fn send(&self, text: String) -> TrailClientResult<()> {
        if self.is_closed() {
            return Err(cancelled());
        }
        self.sink.lock().await.send(Message::text(text)).await.map_err(|error| {
            LOG.debug("The observation write failed.", &[("cause", LogValue::private(&error))]);
            transport_failed()
        })
    }

    async fn receive(&self) -> TrailClientResult<ObservationSocketMessage> {
        let mut closed = self.closed.subscribe();
        tokio::select! {
            biased;
            _ = closed.wait_for(|closed| *closed) => Err(cancelled()),
            message = self.next_message() => message,
        }
    }

    async fn close(&self) {
        if self.closed.send_replace(true) {
            return;
        }
        let frame = CloseFrame { code: CloseCode::Normal, reason: "".into() };
        if let Err(error) = self.sink.lock().await.send(Message::Close(Some(frame))).await {
            LOG.debug("The observation close frame was not sent.", &[("cause", LogValue::private(&error))]);
        }
    }
}
