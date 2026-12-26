//! Client of the adb server's smart-socket protocol, without spawning `adb`.
//!
//! One TCP connection per exchange, as the `adb` client does: `host:transport:<serial>` binds the
//! socket to one device, and `host:track-devices-l` keeps its socket open for updates. The client
//! never starts or kills the server.

use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;

use super::device_list::{AdbDeviceEntry, parse_device_list};
use super::wire::{AdbServerError, LengthPrefixedDecoder, decode_length, encode_request};
use crate::log::{DEVICE as LOG, error_field, private};

/// Trail always talks to the user's default server: on macOS the server holds USB devices
/// exclusively, so a private server would steal them from Android Studio.
pub const DEFAULT_ADDRESS: SocketAddr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 5037));
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(5);
pub const DEFAULT_SHELL_OUTPUT_LIMIT: usize = 1 << 20;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
const TRACK_SERVICE: &str = "host:track-devices-l";

#[derive(Debug, Clone, Copy)]
pub struct AdbServerClient {
    address: SocketAddr,
}

impl Default for AdbServerClient {
    fn default() -> Self {
        Self::new(DEFAULT_ADDRESS)
    }
}

impl AdbServerClient {
    pub fn new(address: SocketAddr) -> Self {
        Self { address }
    }

    /// A `host:` service that answers one length-prefixed payload (`host:version`,
    /// `host:devices-l`, …).
    pub async fn host_query(&self, service: &str) -> Result<Vec<u8>, AdbServerError> {
        deadline(DEFAULT_TIMEOUT, service, self.query(service)).await
    }

    /// [`Self::host_query`] for a service whose name carries a secret
    /// (`host:pair:<code>:<address>`): every error names the service by `label` instead, so the
    /// secret never reaches a log line or a diagnostic.
    pub async fn host_query_redacted(
        &self,
        service: &str,
        label: &str,
        timeout: Duration,
    ) -> Result<Vec<u8>, AdbServerError> {
        deadline(timeout, label, self.query(service)).await.map_err(|error| error.naming(service, label))
    }

    async fn query(&self, service: &str) -> Result<Vec<u8>, AdbServerError> {
        let mut stream = self.connect().await?;
        stream.request(service).await?;
        let mut prefix = stream.read_exact(4).await?;
        // `host:pair` answers OKAY, then a second status of its own before the message
        // (`OKAYFAIL0031Failed: Wrong password…`, measured on adb 37.0.1); success carries the
        // message straight away. The message is what callers parse.
        if prefix == b"FAIL" || prefix == b"OKAY" {
            prefix = stream.read_exact(4).await?;
        }
        let length = decode_length(&prefix).ok_or_else(|| AdbServerError::protocol("invalid length prefix"))?;
        stream.read_exact(length).await
    }

    /// The server's protocol version (`host:version`), as a decimal.
    pub async fn server_version(&self) -> Result<usize, AdbServerError> {
        let payload = self.host_query("host:version").await?;
        decode_length(&payload).ok_or_else(|| AdbServerError::protocol("invalid version payload"))
    }

    /// The current device list (`host:devices-l`).
    pub async fn devices(&self) -> Result<Vec<AdbDeviceEntry>, AdbServerError> {
        let payload = self.host_query("host:devices-l").await?;
        Ok(parse_device_list(&String::from_utf8_lossy(&payload)))
    }

    /// Runs `command` with the legacy `shell:` service on one transport and returns its standard
    /// output and error, merged as the device writes them, until the device closes the stream.
    pub async fn shell(&self, serial: &str, command: &str) -> Result<Vec<u8>, AdbServerError> {
        self.shell_with(serial, command, DEFAULT_SHELL_OUTPUT_LIMIT, DEFAULT_TIMEOUT).await
    }

    pub async fn shell_with(
        &self,
        serial: &str,
        command: &str,
        maximum_output_bytes: usize,
        timeout: Duration,
    ) -> Result<Vec<u8>, AdbServerError> {
        let service = format!("shell:{command}");
        deadline(timeout, &service, async {
            let mut stream = self.connect().await?;
            stream.request(&format!("host:transport:{serial}")).await?;
            stream.request(&service).await?;
            stream.read_to_end(maximum_output_bytes).await
        })
        .await
    }

    /// Each element is the complete device list after a change, starting with the current one.
    /// The stream ends with an error when the server goes away; reconnecting is the caller's
    /// policy. Dropping the receiver closes the connection. Must be called inside a tokio runtime.
    pub fn track_devices(&self) -> mpsc::Receiver<Result<Vec<AdbDeviceEntry>, AdbServerError>> {
        let (sender, receiver) = mpsc::channel(16);
        let client = *self;
        tokio::spawn(async move {
            tokio::select! {
                () = sender.closed() => {}
                result = client.track(&sender) => {
                    if let Err(error) = result && sender.send(Err(error)).await.is_err() {
                        LOG.debug("adb device tracking ended after its consumer left", &[]);
                    }
                }
            }
        });
        receiver
    }

    async fn track(
        &self,
        sender: &mpsc::Sender<Result<Vec<AdbDeviceEntry>, AdbServerError>>,
    ) -> Result<(), AdbServerError> {
        let mut stream = self.connect().await?;
        stream.request(TRACK_SERVICE).await?;
        let mut decoder = LengthPrefixedDecoder::new();
        loop {
            let chunk = stream.read_some().await?;
            if chunk.is_empty() {
                return Err(AdbServerError::Closed { service: TRACK_SERVICE.to_owned() });
            }
            for payload in decoder.feed(&chunk)? {
                let entries = parse_device_list(&String::from_utf8_lossy(&payload));
                if sender.send(Ok(entries)).await.is_err() {
                    return Ok(());
                }
            }
        }
    }

    async fn connect(&self) -> Result<Connection, AdbServerError> {
        let unavailable = AdbServerError::ServerUnavailable { port: self.address.port() };
        let socket = match tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(self.address)).await {
            Ok(Ok(socket)) => socket,
            Ok(Err(error)) => {
                LOG.debug("adb server connection failed", &[error_field(&error), ("address", private(self.address))]);
                return Err(unavailable);
            }
            Err(_) => return Err(unavailable),
        };
        if let Err(error) = socket.set_nodelay(true) {
            LOG.debug("TCP_NODELAY not set on the adb server socket", &[error_field(&error)]);
        }
        Ok(Connection { socket, buffer: Vec::new(), service: String::new() })
    }
}

async fn deadline<T>(
    timeout: Duration,
    service: &str,
    exchange: impl Future<Output = Result<T, AdbServerError>>,
) -> Result<T, AdbServerError> {
    tokio::time::timeout(timeout, exchange)
        .await
        .unwrap_or_else(|_| Err(AdbServerError::TimedOut { service: service.to_owned() }))
}

/// Exact and bounded reads over one adb server socket.
struct Connection {
    socket: TcpStream,
    buffer: Vec<u8>,
    /// The last service requested: what a read error is about.
    service: String,
}

impl Connection {
    /// Sends `service` and consumes the server's `OKAY`; `FAIL` becomes `AdbServerError::Failed`.
    async fn request(&mut self, service: &str) -> Result<(), AdbServerError> {
        self.service = service.to_owned();
        let request = encode_request(service)?;
        if let Err(error) = self.socket.write_all(&request).await {
            LOG.debug("adb request not written", &[error_field(&error)]);
            return Err(self.closed());
        }
        match self.read_exact(4).await?.as_slice() {
            b"OKAY" => Ok(()),
            b"FAIL" => {
                let length = decode_length(&self.read_exact(4).await?)
                    .ok_or_else(|| AdbServerError::protocol("invalid failure length"))?;
                let reason = String::from_utf8_lossy(&self.read_exact(length).await?).into_owned();
                Err(AdbServerError::Failed { service: service.to_owned(), reason })
            }
            _ => Err(AdbServerError::protocol("unexpected status")),
        }
    }

    fn closed(&self) -> AdbServerError {
        AdbServerError::Closed { service: self.service.clone() }
    }

    /// Appends the next chunk to the buffer; 0 at end of stream.
    async fn fill(&mut self) -> Result<usize, AdbServerError> {
        let mut chunk = [0u8; 8192];
        match self.socket.read(&mut chunk).await {
            Ok(count) => {
                self.buffer.extend_from_slice(&chunk[..count]);
                Ok(count)
            }
            Err(error) => {
                LOG.debug("adb read failed", &[error_field(&error)]);
                Err(self.closed())
            }
        }
    }

    async fn read_exact(&mut self, count: usize) -> Result<Vec<u8>, AdbServerError> {
        while self.buffer.len() < count {
            if self.fill().await? == 0 {
                return Err(self.closed());
            }
        }
        Ok(self.buffer.drain(..count).collect())
    }

    /// Whatever is buffered, or the next chunk; empty at end of stream.
    async fn read_some(&mut self) -> Result<Vec<u8>, AdbServerError> {
        if self.buffer.is_empty() {
            self.fill().await?;
        }
        Ok(std::mem::take(&mut self.buffer))
    }

    async fn read_to_end(&mut self, maximum_bytes: usize) -> Result<Vec<u8>, AdbServerError> {
        // Bytes that arrived with the last status belong to the output too.
        while self.buffer.len() <= maximum_bytes && self.fill().await? != 0 {}
        if self.buffer.len() > maximum_bytes {
            return Err(AdbServerError::OutputLimitExceeded { limit: maximum_bytes });
        }
        Ok(std::mem::take(&mut self.buffer))
    }
}
