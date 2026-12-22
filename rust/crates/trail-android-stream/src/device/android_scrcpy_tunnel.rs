//! scrcpy's sockets opened on the device through the adb server's smart socket
//! (`host:transport:<serial>` then `localabstract:<socket>`), the way `adb forward` would but
//! without a port on the host: nothing another local process could connect to first.
//!
//! The server (`tunnel_forward=true`) accepts in its order, video then control, and writes one byte
//! on the video socket once it accepted it. Until it listens, adb fails the open or closes the
//! stream before that byte, so the first socket is retried until the byte arrives, bounded by the
//! source's startup deadline (no signal tells the host the server is listening; scrcpy's own client
//! retries the same way).

use std::io;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use bytes::{Bytes, BytesMut};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpStream;
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::sync::{Mutex, watch};
use trail_android::log::STREAM;
use trail_base::SharedClock;
use trail_logging::LogValue;

/// One stream of the scrcpy server. Reads are pulled by the consumer, so nothing piles up when it
/// is slow.
#[async_trait]
pub trait AndroidScrcpyStreamSocket: Send + Sync {
    /// Up to `maximum_bytes`; empty at the end of the stream and once closed.
    async fn read(&self, maximum_bytes: usize) -> io::Result<Bytes>;
    async fn write(&self, data: &[u8]) -> io::Result<()>;
    /// Ends the socket, releasing a pending read; true when it is proven closed.
    async fn close(&self) -> bool;
}

/// Where scrcpy's sockets come from: each `connect` is the next one in the server's order (video,
/// then control); `close` stops any open still being retried.
#[async_trait]
pub trait AndroidScrcpyTunnel: Send + Sync {
    async fn connect(&self) -> io::Result<Arc<dyn AndroidScrcpyStreamSocket>>;
    async fn close(&self) -> bool;
}

fn closed_error() -> io::Error {
    io::Error::new(io::ErrorKind::NotConnected, "tunnelClosed")
}

pub struct AndroidScrcpyTcpSocket {
    reader: Mutex<Option<OwnedReadHalf>>,
    writer: Mutex<Option<OwnedWriteHalf>>,
    closed: watch::Sender<bool>,
}

impl AndroidScrcpyTcpSocket {
    pub fn new(stream: TcpStream) -> Self {
        let (reader, writer) = stream.into_split();
        Self { reader: Mutex::new(Some(reader)), writer: Mutex::new(Some(writer)), closed: watch::Sender::new(false) }
    }

    async fn until_closed(&self) {
        // The sender lives in `self`, so waiting cannot fail while this borrows it.
        let _ = self.closed.subscribe().wait_for(|closed| *closed).await;
    }
}

#[async_trait]
impl AndroidScrcpyStreamSocket for AndroidScrcpyTcpSocket {
    async fn read(&self, maximum_bytes: usize) -> io::Result<Bytes> {
        let read = async {
            let mut reader = self.reader.lock().await;
            let Some(reader) = reader.as_mut() else { return Ok(Bytes::new()) };
            let mut buffer = BytesMut::with_capacity(maximum_bytes);
            reader.take(maximum_bytes as u64).read_buf(&mut buffer).await?;
            Ok(buffer.freeze())
        };
        tokio::select! {
            biased;
            () = self.until_closed() => Ok(Bytes::new()),
            result = read => result,
        }
    }

    async fn write(&self, data: &[u8]) -> io::Result<()> {
        let write = async {
            let mut writer = self.writer.lock().await;
            let writer = writer.as_mut().ok_or_else(closed_error)?;
            writer.write_all(data).await
        };
        tokio::select! {
            biased;
            () = self.until_closed() => Err(closed_error()),
            result = write => result,
        }
    }

    async fn close(&self) -> bool {
        self.closed.send_replace(true);
        // The pending read and write end on the signal above, then give up their halves.
        self.reader.lock().await.take();
        self.writer.lock().await.take();
        true
    }
}

pub struct AndroidScrcpyAdbTunnel {
    serial: String,
    socket_name: String,
    address: String,
    clock: SharedClock,
    opened: AtomicUsize,
    closed: watch::Sender<bool>,
}

impl AndroidScrcpyAdbTunnel {
    pub const RETRY_INTERVAL: Duration = Duration::from_millis(100);
    const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
    pub const DEFAULT_ADDRESS: &'static str = "127.0.0.1:5037";

    pub fn new(serial: impl Into<String>, socket_name: impl Into<String>, clock: SharedClock) -> Self {
        Self::with_address(serial, socket_name, Self::DEFAULT_ADDRESS, clock)
    }

    pub fn with_address(
        serial: impl Into<String>,
        socket_name: impl Into<String>,
        address: impl Into<String>,
        clock: SharedClock,
    ) -> Self {
        Self {
            serial: serial.into(),
            socket_name: socket_name.into(),
            address: address.into(),
            clock,
            opened: AtomicUsize::new(0),
            closed: watch::Sender::new(false),
        }
    }

    fn is_closed(&self) -> bool {
        *self.closed.borrow()
    }

    async fn attempt(&self, is_video: bool) -> io::Result<Arc<dyn AndroidScrcpyStreamSocket>> {
        let stream = tokio::time::timeout(Self::CONNECT_TIMEOUT, TcpStream::connect(&self.address))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "connectTimedOut"))??;
        stream.set_nodelay(true)?;
        let socket = AndroidScrcpyTcpSocket::new(stream);
        request(&socket, &format!("host:transport:{}", self.serial)).await?;
        request(&socket, &format!("localabstract:{}", self.socket_name)).await?;
        if is_video {
            read_exactly(&socket, 1).await?;
        }
        Ok(Arc::new(socket))
    }
}

#[async_trait]
impl AndroidScrcpyTunnel for AndroidScrcpyAdbTunnel {
    async fn connect(&self) -> io::Result<Arc<dyn AndroidScrcpyStreamSocket>> {
        let is_video = self.opened.load(Ordering::SeqCst) == 0;
        let mut closed = self.closed.subscribe();
        loop {
            if self.is_closed() {
                return Err(closed_error());
            }
            let attempt = tokio::select! {
                _ = closed.wait_for(|closed| *closed) => return Err(closed_error()),
                attempt = self.attempt(is_video) => attempt,
            };
            match attempt {
                Ok(socket) => {
                    self.opened.fetch_add(1, Ordering::SeqCst);
                    return Ok(socket);
                }
                Err(error) => {
                    STREAM.debug(
                        "scrcpy tunnel open retry",
                        &[("video", LogValue::public(is_video)), ("cause", LogValue::private(error))],
                    );
                    tokio::select! {
                        _ = closed.wait_for(|closed| *closed) => return Err(closed_error()),
                        () = self.clock.sleep_for(Self::RETRY_INTERVAL) => {}
                    }
                }
            }
        }
    }

    async fn close(&self) -> bool {
        self.closed.send_replace(true);
        true
    }
}

/// One smart-socket request: `OKAY`, or `FAIL` with a reason (logged, never thrown as text).
async fn request(socket: &dyn AndroidScrcpyStreamSocket, service: &str) -> io::Result<()> {
    // A request is its length in four hex digits, then the service name.
    let length = u16::try_from(service.len()).map_err(|_| io::Error::other("serviceNameTooLong"))?;
    socket.write(format!("{length:04x}{service}").as_bytes()).await?;
    let status = read_exactly(socket, 4).await?;
    if status.as_ref() == b"OKAY" {
        return Ok(());
    }
    if status.as_ref() == b"FAIL" {
        let length = read_exactly(socket, 4).await?;
        let length = std::str::from_utf8(&length).ok().and_then(|text| usize::from_str_radix(text, 16).ok());
        if let Some(length) = length.filter(|length| *length <= 4_096) {
            let reason = read_exactly(socket, length).await?;
            STREAM.debug(
                "scrcpy tunnel adb refused",
                &[
                    ("service", LogValue::public(if service.starts_with("host:") { "transport" } else { "socket" })),
                    ("reason", LogValue::private(String::from_utf8_lossy(&reason))),
                ],
            );
        }
    }
    Err(io::Error::new(io::ErrorKind::ConnectionRefused, "tunnelRefused"))
}

async fn read_exactly(socket: &dyn AndroidScrcpyStreamSocket, count: usize) -> io::Result<Bytes> {
    let mut data = BytesMut::with_capacity(count);
    while data.len() < count {
        let chunk = socket.read(count - data.len()).await?;
        if chunk.is_empty() {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "socketClosed"));
        }
        data.extend_from_slice(&chunk);
    }
    Ok(data.freeze())
}
