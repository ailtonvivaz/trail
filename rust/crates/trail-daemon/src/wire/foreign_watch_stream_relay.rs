//! Relays a watch-only screen stream from another Trail's daemon on this computer, so Trail
//! Desktop and Trail Mobile both watch a held device through their own daemon without touching the
//! holder's Session, leases, presence or control.
//!
//! Reads only what the holding daemon published (its registry and its token); never starts,
//! replaces or stops it.

use std::error::Error;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use trail_base::this_host;

use async_trait::async_trait;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{FutureExt, SinkExt, StreamExt};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use tokio::net::TcpStream;
use tokio::sync::{Mutex, watch};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::Uri;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::{CloseFrame, WebSocketConfig};
use trail_api as api;
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{WatchOpenError, WatchStreamRelay};
use trail_device::DeviceHolder;
use trail_host::{
    DaemonProcessIdentityReading, DaemonSecureFile, SystemDaemonProcessIdentityReader, current_process_id,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenDisplay, ScreenGeometry, ScreenPixelSize};
use trail_stream::{
    EncodedScreenChunk, ScreenStream, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamLimits, ScreenStreamTerminal,
};
use uuid::Uuid;

use super::{DaemonWireHeaders, ScreenStreamWireCodec, wire_json};
use crate::infrastructure::{
    DaemonRegistryIdentityStatus, DaemonRegistryStore, DaemonStatePaths, RegistryProtocolVersion,
};

static LOG: Logger = Logger::new(Area::Daemon, "watch-relay");

const MAXIMUM_TOKEN_BYTES: usize = 4_096;
const MAXIMUM_TEXT_FRAME_BYTES: usize = 1_048_576;
const MAXIMUM_MESSAGE_BYTES: usize =
    ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES + ScreenStreamWireCodec::HEADER_LENGTH + 1_024;
const LOOPBACK_HOSTS: [&str; 3] = ["127.0.0.1", "[::1]", "localhost"];
/// How long the holder may take to accept the connection and answer the upgrade.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(60);

/// Watches a device through the daemon that holds it.
pub struct ForeignWatchStreamRelay;

#[async_trait]
impl WatchStreamRelay for ForeignWatchStreamRelay {
    async fn open(&self, holder: &DeviceHolder, device_id: &DeviceId) -> Result<ScreenStream, WatchOpenError> {
        if holder.data_home.is_empty() {
            let message = "The Trail that holds the device published no data folder.";
            return Err(unavailable(message, "holder_not_running").into());
        }
        let endpoint = HolderEndpoint::resolve(
            Path::new(&holder.data_home),
            &SystemDaemonProcessIdentityReader,
            current_process_id(),
        )?;
        endpoint.open(device_id).await
    }
}

/// Where the holding daemon listens and how to authenticate there.
#[derive(Clone, PartialEq, Eq)]
pub struct HolderEndpoint {
    pub base_url: String,
    pub token: String,
    pub protocol_version: RegistryProtocolVersion,
}

impl HolderEndpoint {
    /// Reads the loopback endpoint and the token that the daemon of `holder_data_home` published,
    /// proving that its PID is still the process the registry names.
    pub fn resolve(
        holder_data_home: &Path,
        identity_reader: &dyn DaemonProcessIdentityReading,
        current_process_id: i32,
    ) -> TrailResult<Self> {
        let not_running = || unavailable("The Trail that holds the device is not running.", "holder_not_running");
        let store = DaemonRegistryStore::new(DaemonStatePaths::new(holder_data_home));
        let registry = store.read().map_err(|error| {
            LOG.debug("Holder daemon registry unavailable", &[("error", LogValue::error(&error))]);
            not_running()
        })?;
        if registry.pid == current_process_id {
            return Err(unavailable("Refused to relay a watch stream to this daemon itself.", "self_relay"));
        }
        let status = store.identity_status(&registry, identity_reader).map_err(|error| {
            LOG.debug("Holder daemon identity check failed", &[("error", LogValue::error(&error))]);
            not_running()
        })?;
        if status != DaemonRegistryIdentityStatus::Matching {
            return Err(not_running());
        }
        if registry.protocol_version != ProtocolVersion::CURRENT.into() {
            let message = "The Trail that holds the device speaks another protocol version.";
            return Err(TrailError::new(TrailErrorCode::ProtocolMismatch, message)
                .detail("holderProtocolVersion", version_text(registry.protocol_version)));
        }
        let not_reachable =
            || unavailable("The Trail that holds the device is not reachable.", "holder_token_unavailable");
        let token = store
            .paths
            .token_path_for_relative(&registry.token_relative_path)
            .and_then(|path| DaemonSecureFile::read_user_only(&path, MAXIMUM_TOKEN_BYTES))
            .map_err(|error| {
                LOG.debug("Holder daemon token unavailable", &[("error", LogValue::error(&error))]);
                not_reachable()
            })?;
        let token = String::from_utf8_lossy(&token).trim().to_owned();
        if token.is_empty() {
            return Err(not_reachable());
        }
        Ok(Self { base_url: registry.base_url, token, protocol_version: registry.protocol_version })
    }

    /// Opens the holder's screen stream of `device_id` as a viewer.
    pub async fn open(&self, device_id: &DeviceId) -> Result<ScreenStream, WatchOpenError> {
        // The holder's token only ever goes to a daemon on this computer.
        let address = loopback_address(&self.base_url).ok_or_else(|| {
            unavailable(
                concat!("The Trail that holds the device does not listen on ", this_host!(), "."),
                "holder_not_loopback",
            )
        })?;
        let socket = match tokio::time::timeout(CONNECT_TIMEOUT, self.connect(&address)).await {
            Ok(connected) => connected.map_err(unreachable)?,
            Err(elapsed) => return Err(unreachable(elapsed.into())),
        };
        let connection = Arc::new(RelayConnection::new(socket));
        let opened = match open_handshake(&connection, device_id).await {
            Ok(opened) => opened,
            Err(error) => {
                connection.close().await;
                return Err(error);
            }
        };
        let codec = match opened.codec {
            api::ScreenStreamOpenedEventCodec::H264 => ScreenStreamCodec::H264,
            api::ScreenStreamOpenedEventCodec::Hevc => ScreenStreamCodec::Hevc,
        };
        let (next, keyframe, close) = (connection.clone(), connection.clone(), connection);
        Ok(ScreenStream::new(
            format!("stream-relay-{}", Uuid::new_v4()),
            DeviceId::parse(&opened.device_id).unwrap_or_else(|_| device_id.clone()),
            opened.session_id,
            opened.generation,
            move || next_event(next.clone()),
            move || {
                let connection = keyframe.clone();
                tokio::spawn(async move { connection.request_keyframe().await });
            },
            move || {
                let connection = close.clone();
                async move { connection.close().await }
            },
        )
        .with_codec(codec))
    }

    async fn connect(&self, address: &str) -> Result<HolderSocket, RelayFailure> {
        let mut request = format!("ws://{address}/v0/screen-streams").into_client_request()?;
        let headers = request.headers_mut();
        headers.insert("Authorization", format!("Bearer {}", self.token).parse()?);
        headers.insert(DaemonWireHeaders::PROTOCOL_VERSION, version_text(self.protocol_version).parse()?);
        let stream = TcpStream::connect(address).await?;
        let configuration = WebSocketConfig::default()
            .max_message_size(Some(MAXIMUM_MESSAGE_BYTES))
            .max_frame_size(Some(MAXIMUM_MESSAGE_BYTES));
        let (socket, _) = tokio_tungstenite::client_async_with_config(request, stream, Some(configuration)).await?;
        Ok(socket)
    }
}

/// The `host:port` of a base URL on this computer.
fn loopback_address(base_url: &str) -> Option<String> {
    let url: Uri = base_url.parse().ok()?;
    let host = url.host()?.to_ascii_lowercase();
    LOOPBACK_HOSTS.contains(&host.as_str()).then(|| format!("{host}:{}", url.port_u16().unwrap_or(80)))
}

fn version_text(version: RegistryProtocolVersion) -> String {
    format!("{}.{}", version.major, version.minor)
}

fn unavailable(message: &str, reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, message).detail("reason", reason)
}

fn mismatch(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

type RelayFailure = Box<dyn Error + Send + Sync>;

fn unreachable(failure: RelayFailure) -> WatchOpenError {
    LOG.debug("Holder screen stream did not open", &[("error", LogValue::private(&failure))]);
    WatchOpenError::Unreachable
}

#[derive(Deserialize)]
struct EventDiscriminator {
    r#type: String,
}

async fn open_handshake(
    connection: &RelayConnection,
    device_id: &DeviceId,
) -> Result<api::ScreenStreamOpenedEvent, WatchOpenError> {
    let open = api::ScreenStreamOpen {
        r#type: "stream.open".to_owned(),
        request_id: Uuid::new_v4().to_string(),
        device_id: device_id.as_str().to_owned(),
        client_kind: api::ClientKind::Desktop,
        client_instance_id: format!("watch-relay-{}", Uuid::new_v4()),
        watch: Some(true),
    };
    let text = wire_json(&open).map_err(|error| unreachable(error.into()))?;
    connection.send(text).await.map_err(unreachable)?;
    let reply = match connection.receive().await {
        Some(message) => message.map_err(unreachable)?,
        None => return Err(unreachable("the relay closed while it opened".into())),
    };
    let HolderMessage::Text(text) = reply else {
        return Err(mismatch("Holder sent binary media before stream.opened.").into());
    };
    if text.len() > MAXIMUM_TEXT_FRAME_BYTES {
        return Err(mismatch("Holder sent an oversized stream frame.").into());
    }
    fn read<T: DeserializeOwned>(text: &str) -> Result<T, WatchOpenError> {
        serde_json::from_str(text).map_err(|error| unreachable(error.into()))
    }
    let kind = read::<EventDiscriminator>(&text)?.r#type;
    match kind.as_str() {
        "stream.opened" => read(&text),
        "stream.error" => {
            let error: api::ScreenStreamPreOpenErrorEvent = read(&text)?;
            Err(holder_error(error.error_code, error.error_message, error.retryable, error.error_details).into())
        }
        _ => Err(mismatch("Holder sent an unexpected pre-open stream event.").detail("type", kind).into()),
    }
}

async fn next_event(connection: Arc<RelayConnection>) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
    let failure = ScreenStreamTerminal::producer_failure;
    loop {
        let message = match connection.receive().await {
            None => return Ok(None),
            Some(Ok(message)) => message,
            Some(Err(error)) => {
                LOG.debug("Foreign watch relay lost the holder", &[("error", LogValue::private(&error))]);
                let message = "The connection to the Trail that holds the device dropped.";
                return Err(failure(
                    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true),
                ));
            }
        };
        let text = match message {
            HolderMessage::Binary(frame) => {
                return relayed_frame(&frame).map(Some).map_err(|error| {
                    LOG.debug("Holder frame refused", &[("error", LogValue::private(&error))]);
                    failure(mismatch("Holder sent an invalid binary screen stream frame."))
                });
            }
            HolderMessage::Text(text) => text,
        };
        if text.len() > MAXIMUM_TEXT_FRAME_BYTES {
            return Err(failure(mismatch("Holder sent an oversized screen stream text frame.")));
        }
        let malformed = |message: &'static str| {
            move |error: serde_json::Error| {
                LOG.debug("Holder event refused", &[("error", LogValue::private(&error))]);
                failure(mismatch(message))
            }
        };
        let event: EventDiscriminator =
            serde_json::from_str(&text).map_err(malformed("Holder sent a malformed screen stream text frame."))?;
        match event.r#type.as_str() {
            "stream.closed" => return Ok(None),
            "stream.error" => {
                let error: api::ScreenStreamActiveErrorEvent =
                    serde_json::from_str(&text).map_err(malformed("Holder sent a malformed screen stream error."))?;
                return Err(failure(holder_error(
                    error.error_code,
                    error.error_message,
                    error.retryable,
                    error.error_details,
                )));
            }
            // What only matters to the holder's own viewers: readiness, keyframe acknowledgements,
            // statistics, touches and pongs.
            _ => continue,
        }
    }
}

/// An error of the holder's in this daemon's terms, with its code, message and details.
fn holder_error(
    code: api::ErrorCode,
    message: String,
    retryable: bool,
    details: Option<Vec<api::ErrorDetail>>,
) -> TrailError {
    let code = TrailErrorCode::from_raw(code.as_str()).unwrap_or(TrailErrorCode::DaemonUnavailable);
    let error = TrailError::new(code, message).retryable(retryable);
    details.into_iter().flatten().fold(error, |error, detail| error.detail(detail.key, detail.value))
}

fn relayed_frame(frame: &[u8]) -> Result<ScreenStreamEvent, RelayFailure> {
    let decoded = ScreenStreamWireCodec::decode_tagged(frame)?;
    let chunk = attach_content_rotation(decoded.content_rotation, decoded.chunk)?;
    Ok(if decoded.companion { ScreenStreamEvent::Companion(chunk) } else { ScreenStreamEvent::Chunk(chunk) })
}

/// Puts the turn a frame declares in its geometry, where this daemon's own frames carry it.
fn attach_content_rotation(
    content_rotation: Option<i64>,
    mut chunk: EncodedScreenChunk,
) -> TrailResult<EncodedScreenChunk> {
    let (Some(content_rotation), Some(pixel_size)) = (content_rotation, chunk.geometry.pixel_size) else {
        return Ok(chunk);
    };
    let quarter_turned = content_rotation % 2 == 1;
    let native_size =
        if quarter_turned { ScreenPixelSize::new(pixel_size.height, pixel_size.width)? } else { pixel_size };
    let display = ScreenDisplay::new(0, 1, None, native_size, content_rotation)?;
    chunk.geometry = ScreenGeometry::new(
        chunk.geometry.viewport_in_screen_points,
        Some(pixel_size),
        chunk.geometry.scale,
        None,
        Some(display),
        None,
    )?;
    Ok(chunk)
}

type HolderSocket = WebSocketStream<TcpStream>;

enum HolderMessage {
    Text(String),
    Binary(Vec<u8>),
}

struct RelayConnection {
    sink: Mutex<Option<SplitSink<HolderSocket, Message>>>,
    stream: Mutex<Option<SplitStream<HolderSocket>>>,
    closed: watch::Sender<bool>,
}

impl RelayConnection {
    fn new(socket: HolderSocket) -> Self {
        let (sink, stream) = socket.split();
        Self { sink: Mutex::new(Some(sink)), stream: Mutex::new(Some(stream)), closed: watch::Sender::new(false) }
    }

    /// Returns once `close` was called.
    async fn closing(&self) {
        // The sender lives in `self`, so the wait cannot fail while it is borrowed.
        let _ = self.closed.subscribe().wait_for(|closed| *closed).await;
    }

    async fn send(&self, text: String) -> Result<(), RelayFailure> {
        let sending = async {
            match self.sink.lock().await.as_mut() {
                Some(sink) => Ok(sink.send(Message::text(text)).await?),
                None => Err("the relay is closed".into()),
            }
        };
        tokio::select! {
            biased;
            () = self.closing() => Err("the relay closed while it sent".into()),
            sent = sending => sent,
        }
    }

    /// The holder's next message, or `None` once this side closed the connection.
    async fn receive(&self) -> Option<Result<HolderMessage, RelayFailure>> {
        let receiving = async {
            let mut stream = self.stream.lock().await;
            let stream = stream.as_mut()?;
            loop {
                return Some(match stream.next().await {
                    Some(Ok(Message::Text(text))) => Ok(HolderMessage::Text(text.as_str().to_owned())),
                    Some(Ok(Message::Binary(frame))) => Ok(HolderMessage::Binary(frame.into())),
                    Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => continue,
                    Some(Ok(Message::Close(_))) | None => Err("the holder closed the connection".into()),
                    Some(Err(error)) => Err(error.into()),
                });
            }
        };
        tokio::select! {
            biased;
            () = self.closing() => None,
            message = receiving => message,
        }
    }

    /// Best effort: the stream may already be closing.
    async fn request_keyframe(&self) {
        let request = api::ScreenStreamRequestKeyframe {
            r#type: "stream.requestKeyframe".to_owned(),
            request_id: Uuid::new_v4().to_string(),
        };
        let sent = match wire_json(&request) {
            Ok(text) => self.send(text).await,
            Err(error) => Err(error.into()),
        };
        if let Err(error) = sent {
            LOG.debug("Watch relay keyframe request failed", &[("error", LogValue::private(&error))]);
        }
    }

    /// Ends the connection and any `receive` in flight. Repeated calls do nothing.
    async fn close(&self) {
        if self.closed.send_replace(true) {
            return;
        }
        drop(self.stream.lock().await.take());
        let Some(mut sink) = self.sink.lock().await.take() else { return };
        let frame = CloseFrame { code: CloseCode::Normal, reason: Default::default() };
        // Sent only if the connection takes it at once: a holder that stopped reading must not
        // keep the viewer from closing.
        if let Some(Err(error)) = sink.send(Message::Close(Some(frame))).now_or_never() {
            LOG.debug("The relay's close was not sent", &[("error", LogValue::private(&error))]);
        }
    }
}
