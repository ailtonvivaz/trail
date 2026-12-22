//! The socket of the screen stream, behind a trait, and its WebSocket implementation.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt as _, StreamExt as _};
use tokio::sync::{Mutex, watch};
use tokio_tungstenite::tungstenite::error::CapacityError;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::{Error as SocketError, Message};
use trail_base::{ContinuousRuntimeClock, RuntimeClock as _};
use trail_logging::{Area, LogValue, Logger};

use super::screen_stream_binary_codec::ScreenStreamBinaryLimits;
use super::screen_stream_protocol::ScreenStreamProtocol;
use crate::wire::{DaemonSocket, SocketConnectFailure, connect_socket};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "screen-stream");

const PATH: &str = "/v0/screen-streams";
const MINIMUM_CONNECT_TIMEOUT: Duration = Duration::from_millis(1);
const MAXIMUM_CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamSocketMessage {
    Text(String),
    Binary(Bytes),
}

/// `send`, `receive` and `close` may be in progress at the same time; `close` ends the other two.
#[async_trait]
pub trait ScreenStreamSocket: Send + Sync {
    async fn send(&self, text: String) -> TrailClientResult<()>;
    async fn receive(&self) -> TrailClientResult<ScreenStreamSocketMessage>;
    async fn close(&self);
}

#[async_trait]
pub trait ScreenStreamSocketFactory: Send + Sync {
    async fn connect(
        &self,
        endpoint: &DaemonEndpoint,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<Arc<dyn ScreenStreamSocket>>;
}

pub struct SystemScreenStreamSocketFactory;

#[async_trait]
impl ScreenStreamSocketFactory for SystemScreenStreamSocketFactory {
    async fn connect(
        &self,
        endpoint: &DaemonEndpoint,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<Arc<dyn ScreenStreamSocket>> {
        let timeout = Duration::from_nanos(timeout_nanoseconds).clamp(MINIMUM_CONNECT_TIMEOUT, MAXIMUM_CONNECT_TIMEOUT);
        let clock = ContinuousRuntimeClock;
        let connected = tokio::select! {
            connected = connect_socket(endpoint, PATH, ScreenStreamBinaryLimits::MAXIMUM_MESSAGE_BYTES) => connected,
            () = clock.sleep_for(timeout) => return Err(unavailable()),
        };
        match connected {
            Ok(socket) => Ok(Arc::new(WebSocketScreenStreamSocket::new(socket))),
            Err(failure) => Err(connect_error(failure)),
        }
    }
}

pub struct WebSocketScreenStreamSocket {
    sink: Mutex<Option<SplitSink<DaemonSocket, Message>>>,
    stream: Mutex<Option<SplitStream<DaemonSocket>>>,
    closed: watch::Sender<bool>,
}

impl WebSocketScreenStreamSocket {
    /// `socket` must accept messages up to [`ScreenStreamBinaryLimits::MAXIMUM_MESSAGE_BYTES`].
    pub fn new(socket: DaemonSocket) -> Self {
        let (sink, stream) = socket.split();
        Self { sink: Mutex::new(Some(sink)), stream: Mutex::new(Some(stream)), closed: watch::Sender::new(false) }
    }

    async fn until_closed(&self) {
        let mut closed = self.closed.subscribe();
        // The sender is owned by `self`, so waiting only ends by the value.
        let _ = closed.wait_for(|closed| *closed).await;
    }

    async fn read(&self) -> TrailClientResult<ScreenStreamSocketMessage> {
        let mut guard = self.stream.lock().await;
        let stream = guard.as_mut().ok_or_else(cancelled)?;
        loop {
            match stream.next().await {
                // The transport ceiling is sized for media; text events keep their own, smaller one.
                Some(Ok(Message::Text(text))) => {
                    if text.len() > ScreenStreamProtocol::MAXIMUM_TEXT_FRAME_BYTES {
                        return Err(message_too_big());
                    }
                    return Ok(ScreenStreamSocketMessage::Text(text.as_str().to_owned()));
                }
                Some(Ok(Message::Binary(data))) => return Ok(ScreenStreamSocketMessage::Binary(data)),
                Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => {}
                Some(Ok(Message::Close(_))) | None => return Err(failed()),
                Some(Err(error)) => return Err(transport_error(&error)),
            }
        }
    }
}

#[async_trait]
impl ScreenStreamSocket for WebSocketScreenStreamSocket {
    async fn send(&self, text: String) -> TrailClientResult<()> {
        let write = async {
            let mut guard = self.sink.lock().await;
            let sink = guard.as_mut().ok_or_else(cancelled)?;
            sink.send(Message::text(text)).await.map_err(|error| transport_error(&error))
        };
        tokio::select! {
            biased;
            () = self.until_closed() => Err(cancelled()),
            sent = write => sent,
        }
    }

    async fn receive(&self) -> TrailClientResult<ScreenStreamSocketMessage> {
        tokio::select! {
            biased;
            () = self.until_closed() => Err(cancelled()),
            message = self.read() => message,
        }
    }

    async fn close(&self) {
        if self.closed.send_replace(true) {
            return;
        }
        let farewell = async {
            if let Some(mut sink) = self.sink.lock().await.take() {
                let frame = CloseFrame { code: CloseCode::Normal, reason: "".into() };
                if let Err(error) = sink.send(Message::Close(Some(frame))).await {
                    LOG.debug("The screen stream close frame was not sent.", &[("cause", LogValue::private(&error))]);
                }
            }
            self.stream.lock().await.take();
        };
        let clock = ContinuousRuntimeClock;
        tokio::select! {
            () = farewell => {}
            () = clock.sleep_for(CLOSE_TIMEOUT) => {
                LOG.debug("The screen stream socket did not close in time.", &[]);
            }
        }
    }
}

fn connect_error(failure: SocketConnectFailure) -> TrailClientError {
    let error = |code, message: &str| TrailClientError::new(code, message);
    match failure {
        SocketConnectFailure::Status(401) => error(
            TrailClientErrorCode::Unauthenticated,
            "The daemon rejected the current screen stream credential.",
        ),
        SocketConnectFailure::Status(403) => {
            error(TrailClientErrorCode::Forbidden, "The daemon refused the screen stream connection.")
        }
        SocketConnectFailure::Status(400..=499) => {
            error(TrailClientErrorCode::ProtocolMismatch, "The daemon rejected the screen stream handshake.")
        }
        SocketConnectFailure::Status(500..=599) => error(
            TrailClientErrorCode::DaemonUnavailable,
            "The daemon could not accept the screen stream handshake.",
        )
        .retryable(true),
        SocketConnectFailure::Status(_) => failed(),
        SocketConnectFailure::Transport(cause) => {
            LOG.debug("The screen stream did not connect.", &[("cause", LogValue::private(&cause))]);
            unavailable()
        }
    }
}

fn transport_error(error: &SocketError) -> TrailClientError {
    LOG.debug("The screen stream socket failed.", &[("cause", LogValue::private(error))]);
    match error {
        SocketError::Capacity(CapacityError::MessageTooLong { .. }) => message_too_big(),
        SocketError::Io(_) => unavailable(),
        _ => failed(),
    }
}

fn unavailable() -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::DaemonUnavailable,
        "The screen stream transport is temporarily unavailable.",
    )
    .retryable(true)
}

fn failed() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The screen stream transport failed.")
        .retryable(true)
}

fn message_too_big() -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon sent a screen stream message larger than the protocol allows.",
    )
}

fn cancelled() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Cancelled, "The screen stream was cancelled.")
}
