//! Follows the adb server's device list as it changes: `host:track-devices-l` on the server's
//! smart socket (127.0.0.1:5037, or `ANDROID_ADB_SERVER_PORT`). The server answers `OKAY`, then
//! sends the whole list (4 hex digits of length, then the text) right away and again on every
//! change: a device that appears, leaves, or goes from `offline` to `device`.
//!
//! No process is spawned. When the server is not running or goes away, the tracker reconnects
//! with a backoff; it never starts the server (Trail's own `adb` commands do). Meanwhile the
//! consumer's safety interval is what notices changes.

use std::collections::HashMap;
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use trail_base::{
    Buffering, ContinuousRuntimeClock, EventSender, EventStream, OwnedTask, SharedClock, Termination, event_stream,
};

pub const DEFAULT_SERVER_PORT: u16 = 5037;
const TRACK_REQUEST: &str = "host:track-devices-l";
/// A device list is a few lines; anything past this is not adb.
const MAXIMUM_PAYLOAD_BYTES: usize = 64 * 1_024;

/// One open connection to the adb server.
pub trait AdbSocket: AsyncRead + AsyncWrite + Send + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Unpin> AdbSocket for T {}

#[async_trait]
pub trait AdbSocketConnecting: Send + Sync {
    async fn connect(&self, host: &str, port: u16) -> std::io::Result<Box<dyn AdbSocket>>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TcpAdbSocketConnector;

#[async_trait]
impl AdbSocketConnecting for TcpAdbSocketConnector {
    async fn connect(&self, host: &str, port: u16) -> std::io::Result<Box<dyn AdbSocket>> {
        Ok(Box::new(TcpStream::connect((host, port)).await?))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Backoff {
    pub initial: Duration,
    pub maximum: Duration,
}

impl Default for Backoff {
    fn default() -> Self {
        Self { initial: Duration::from_millis(500), maximum: Duration::from_secs(2) }
    }
}

#[derive(Debug)]
enum TrackerError {
    Closed,
    Refused(String),
    MalformedLength(String),
    Connection(std::io::Error),
}

impl fmt::Display for TrackerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Closed => f.write_str("the adb server closed the connection"),
            Self::Refused(reason) => write!(f, "the adb server refused the request: {reason}"),
            Self::MalformedLength(header) => write!(f, "the adb server sent an invalid length \"{header}\""),
            Self::Connection(error) => write!(f, "{error}"),
        }
    }
}

/// The daemon writes these diagnostics (connection lost, server absent) at debug level.
pub type TrackerLog = Arc<dyn Fn(&str) + Send + Sync>;

#[derive(Clone)]
pub struct AndroidAdbDeviceTracker {
    host: String,
    port: u16,
    connector: Arc<dyn AdbSocketConnecting>,
    backoff: Backoff,
    clock: SharedClock,
    log: TrackerLog,
}

impl AndroidAdbDeviceTracker {
    /// The tracker of the server this process's environment names.
    pub fn new(environment: &HashMap<String, String>, log: TrackerLog) -> Self {
        Self::with_connector(
            "127.0.0.1",
            Self::server_port(environment),
            Arc::new(TcpAdbSocketConnector),
            Backoff::default(),
            ContinuousRuntimeClock::shared(),
            log,
        )
    }

    pub fn with_connector(
        host: impl Into<String>,
        port: u16,
        connector: Arc<dyn AdbSocketConnecting>,
        backoff: Backoff,
        clock: SharedClock,
        log: TrackerLog,
    ) -> Self {
        Self { host: host.into(), port, connector, backoff, clock, log }
    }

    /// The port adb itself uses: `ANDROID_ADB_SERVER_PORT` when it is a valid port, else 5037.
    pub fn server_port(environment: &HashMap<String, String>) -> u16 {
        environment
            .get("ANDROID_ADB_SERVER_PORT")
            .and_then(|raw| raw.trim().parse::<u16>().ok())
            .filter(|port| *port > 0)
            .unwrap_or(DEFAULT_SERVER_PORT)
    }

    /// Yields once per change of the device list (latest-only), including the first list of each
    /// connection when it differs from the last one seen. Dropping the stream ends the tracking
    /// and closes the socket. Must be called inside a tokio runtime.
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let tracker = self.clone();
        let yields = sender.clone();
        let task = OwnedTask::spawn(async move { tracker.run(yields).await });
        sender.on_termination(move |_: Termination| task.cancel());
        stream
    }

    async fn run(&self, changes: EventSender<()>) {
        let mut delay = self.backoff.initial;
        let mut last_list: Option<String> = None;
        loop {
            let error = self
                .track(&mut |list| {
                    // A connection that delivered a list is healthy: the next loss starts over.
                    delay = self.backoff.initial;
                    if last_list.as_deref() == Some(list.as_str()) {
                        return;
                    }
                    last_list = Some(list);
                    changes.send(());
                })
                .await;
            (self.log)(&format!(
                "adb device tracking on port {} stopped; retrying in {} ms: {error}",
                self.port,
                delay.as_millis()
            ));
            // The server may be gone: the last list is stale. Forget it and signal once so the
            // consumer reads the real state again instead of keeping an old list.
            if last_list.take().is_some() {
                changes.send(());
            }
            self.clock.sleep_for(delay).await;
            delay = if delay >= self.backoff.maximum / 2 { self.backoff.maximum } else { delay * 2 };
        }
    }

    /// One connection: returns only when it ends (closed, refused, refused request). Dropping the
    /// socket closes it.
    async fn track(&self, received: &mut (dyn FnMut(String) + Send)) -> TrackerError {
        match self.follow(received).await {
            Ok(never) => match never {},
            Err(error) => error,
        }
    }

    async fn follow(
        &self,
        received: &mut (dyn FnMut(String) + Send),
    ) -> Result<std::convert::Infallible, TrackerError> {
        let mut socket = self.connector.connect(&self.host, self.port).await.map_err(TrackerError::Connection)?;
        socket.write_all(&request(TRACK_REQUEST)).await.map_err(TrackerError::Connection)?;
        let status = read_exactly(4, &mut socket).await?;
        if status != b"OKAY" {
            // `FAIL` carries its reason as one more block.
            let mut reason = String::from_utf8_lossy(&status).into_owned();
            match read_block(&mut socket).await {
                Ok(detail) => reason = format!("{reason}: {detail}"),
                Err(error) => {
                    (self.log)(&format!("adb refused device tracking without a readable reason: {error}"));
                }
            }
            return Err(TrackerError::Refused(reason));
        }
        loop {
            received(read_block(&mut socket).await?);
        }
    }
}

/// adb's smart-socket request: the length as 4 hex digits, then the text.
pub fn request(command: &str) -> Vec<u8> {
    let mut frame = format!("{:04x}", command.len()).into_bytes();
    frame.extend_from_slice(command.as_bytes());
    frame
}

/// One length-prefixed block of text.
async fn read_block(socket: &mut Box<dyn AdbSocket>) -> Result<String, TrackerError> {
    let header = read_exactly(4, socket).await?;
    let text = String::from_utf8_lossy(&header);
    let length = usize::from_str_radix(&text, 16)
        .ok()
        .filter(|length| *length <= MAXIMUM_PAYLOAD_BYTES)
        .ok_or_else(|| TrackerError::MalformedLength(text.clone().into_owned()))?;
    let payload = read_exactly(length, socket).await?;
    Ok(String::from_utf8_lossy(&payload).into_owned())
}

async fn read_exactly(count: usize, socket: &mut Box<dyn AdbSocket>) -> Result<Vec<u8>, TrackerError> {
    let mut data = vec![0; count];
    match socket.read_exact(&mut data).await {
        Ok(_) => Ok(data),
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => Err(TrackerError::Closed),
        Err(error) => Err(TrackerError::Connection(error)),
    }
}
