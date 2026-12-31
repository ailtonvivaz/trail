//! Watching a device through the other Trail that holds it: which holders are refused, and what
//! crosses the connection to one that answers.

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use hyper::body::Bytes;
use serde_json::{Value, json};
use time::OffsetDateTime;
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_daemon::infrastructure::{DaemonRegistry, DaemonRegistryStore, DaemonStatePaths, RegistryProtocolVersion};
use trail_daemon::wire::{HolderEndpoint, ScreenStreamWireCodec};
use trail_daemon_application::WatchOpenError;
use trail_host::{
    DaemonInfrastructureResult, DaemonProcessIdentityLookup, DaemonProcessIdentityReading, DaemonProcessStartIdentity,
    DaemonSecureFile,
};
use trail_runtime::{ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStream, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamFormat,
    ScreenStreamTerminalDisposition,
};

const BOOT_ID: &str = "boot-foreign";
const BASE_URL: &str = "http://127.0.0.1:49152";
const LIMIT: Duration = Duration::from_secs(5);

struct StubIdentityReader(DaemonProcessIdentityLookup);

impl DaemonProcessIdentityReading for StubIdentityReader {
    fn lookup(&self, _process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        Ok(self.0.clone())
    }
}

fn identity() -> DaemonProcessStartIdentity {
    DaemonProcessStartIdentity::new("darwin:99999:123:456").unwrap()
}

fn registry(paths: &DaemonStatePaths, protocol_version: RegistryProtocolVersion) -> DaemonRegistry {
    let now = OffsetDateTime::from_unix_timestamp(1_786_089_600).unwrap();
    DaemonRegistry::new(
        protocol_version,
        identity().process_id,
        identity(),
        BOOT_ID,
        BASE_URL,
        "127.0.0.1:49152",
        paths.token_relative_path(BOOT_ID).unwrap(),
        now,
        now,
    )
}

fn resolve(home: &Path, lookup: DaemonProcessIdentityLookup, own_pid: i32) -> Result<HolderEndpoint, TrailError> {
    HolderEndpoint::resolve(home, &StubIdentityReader(lookup), own_pid)
}

fn refusal(result: Result<HolderEndpoint, TrailError>) -> (TrailErrorCode, bool, Option<String>) {
    let error = result.err().unwrap();
    (error.code, error.retryable, error.detail_value("reason").map(str::to_owned))
}

#[test]
fn a_holder_folder_without_a_running_daemon_is_refused_and_stays_untouched() {
    let home = tempfile::tempdir().unwrap();
    let refused = refusal(resolve(home.path(), DaemonProcessIdentityLookup::NotRunning, 1));
    assert_eq!(refused, (TrailErrorCode::DaemonUnavailable, false, Some("holder_not_running".to_owned())));
    assert_eq!(std::fs::read_dir(home.path()).unwrap().count(), 0);
}

#[test]
fn a_holder_whose_process_is_gone_or_that_speaks_another_protocol_is_refused() {
    let home = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(home.path());
    let store = DaemonRegistryStore::new(paths.clone());
    let token_path = paths.token_path(BOOT_ID).unwrap();
    DaemonSecureFile::write_atomically(b"secret-token\n", &token_path).unwrap();
    let running = || DaemonProcessIdentityLookup::Running(identity());

    store.write(&registry(&paths, ProtocolVersion::CURRENT.into())).unwrap();
    let gone = refusal(resolve(home.path(), DaemonProcessIdentityLookup::NotRunning, 1));
    assert_eq!(gone, (TrailErrorCode::DaemonUnavailable, false, Some("holder_not_running".to_owned())));
    let itself = refusal(resolve(home.path(), running(), identity().process_id));
    assert_eq!(itself, (TrailErrorCode::DaemonUnavailable, false, Some("self_relay".to_owned())));

    store.write(&registry(&paths, RegistryProtocolVersion { major: 0, minor: 1 })).unwrap();
    let mismatch = resolve(home.path(), running(), 1).err().unwrap();
    assert_eq!((mismatch.code, mismatch.retryable), (TrailErrorCode::ProtocolMismatch, false));
    assert_eq!(mismatch.detail_value("holderProtocolVersion"), Some("0.1"));

    store.write(&registry(&paths, ProtocolVersion::CURRENT.into())).unwrap();
    let endpoint = resolve(home.path(), running(), 1).ok().unwrap();
    assert_eq!((endpoint.base_url.as_str(), endpoint.token.as_str()), (BASE_URL, "secret-token"));
    assert!(endpoint.protocol_version == ProtocolVersion::CURRENT.into());

    DaemonSecureFile::write_atomically(b" \n", &token_path).unwrap();
    let blank = refusal(resolve(home.path(), running(), 1));
    assert_eq!(blank, (TrailErrorCode::DaemonUnavailable, false, Some("holder_token_unavailable".to_owned())));
    DaemonSecureFile::remove_if_present(&token_path).unwrap();
    let missing = refusal(resolve(home.path(), running(), 1));
    assert_eq!(missing, (TrailErrorCode::DaemonUnavailable, false, Some("holder_token_unavailable".to_owned())));
}

fn device() -> DeviceId {
    DeviceId::parse("ios-simulator:example").unwrap()
}

fn endpoint(base_url: String) -> HolderEndpoint {
    HolderEndpoint { base_url, token: "secret-token".to_owned(), protocol_version: ProtocolVersion::CURRENT.into() }
}

async fn opening_error(endpoint: HolderEndpoint) -> WatchOpenError {
    endpoint.open(&device()).await.err().unwrap()
}

#[tokio::test]
async fn a_holder_off_this_computer_is_refused_before_the_token_is_sent() {
    for base_url in ["http://192.0.2.10:49152", "http://localhost.example.com:49152", "not a url"] {
        let WatchOpenError::Trail(error) = opening_error(endpoint(base_url.to_owned())).await else {
            panic!("{base_url} was not refused");
        };
        assert_eq!((error.code, error.retryable), (TrailErrorCode::DaemonUnavailable, false));
        assert_eq!(error.detail_value("reason"), Some("holder_not_loopback"));
    }
}

/// The daemon that holds the device, as the relay sees it: one accepted connection.
struct Holder {
    socket: WebSocketStream<TcpStream>,
    authorization: String,
    protocol: String,
    open: Value,
}

impl Holder {
    async fn accept(listener: TcpListener) -> Self {
        let (stream, _) = listener.accept().await.unwrap();
        let headers = Arc::new(Mutex::new((String::new(), String::new())));
        let seen = headers.clone();
        #[allow(clippy::result_large_err)]
        let read_headers = move |request: &Request, response: Response| {
            assert_eq!(request.uri().path(), "/v0/screen-streams");
            let value = |name: &str| request.headers()[name].to_str().unwrap().to_owned();
            *seen.lock().unwrap() = (value("Authorization"), value("X-Trail-Protocol-Version"));
            Ok(response)
        };
        let mut socket = tokio_tungstenite::accept_hdr_async(stream, read_headers).await.unwrap();
        let open = socket.next().await.unwrap().unwrap().into_text().unwrap();
        let (authorization, protocol) = headers.lock().unwrap().clone();
        Self { socket, authorization, protocol, open: serde_json::from_str(open.as_str()).unwrap() }
    }

    async fn say(&mut self, event: Value) {
        self.socket.send(Message::text(event.to_string())).await.unwrap();
    }

    async fn say_opened(&mut self) {
        let event = json!({
            "version": {"major": 0, "minor": 12}, "sequence": 1, "type": "stream.opened",
            "correlationId": self.open["requestId"], "streamId": "stream-of-holder",
            "deviceId": "ios-simulator:renamed", "sessionId": "session-of-holder", "generation": 4,
            "codec": "hevc", "format": "avcc",
        });
        self.say(event).await;
    }
}

async fn listen() -> (TcpListener, HolderEndpoint) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = endpoint(format!("http://{}", listener.local_addr().unwrap()));
    (listener, endpoint)
}

/// A relayed stream and the holder at its other end.
async fn relayed() -> (ScreenStream, Holder) {
    let (listener, endpoint) = listen().await;
    let holder = async {
        let mut holder = Holder::accept(listener).await;
        holder.say_opened().await;
        holder
    };
    let device = device();
    let (stream, holder) = tokio::join!(endpoint.open(&device), holder);
    (stream.unwrap(), holder)
}

fn frame(sequence: u64, content_rotation: Option<i64>) -> EncodedScreenChunk {
    let size = ScreenPixelSize::new(640, 320).unwrap();
    let display = content_rotation.map(|turns| {
        let native = if turns % 2 == 1 { ScreenPixelSize::new(320, 640).unwrap() } else { size };
        ScreenDisplay::new(0, 1, None, native, turns).unwrap()
    });
    let viewport = ScreenRect::new(0.0, 0.0, 640.0, 320.0).unwrap();
    EncodedScreenChunk::new(
        ScreenStreamChunkKind::Keyframe,
        ScreenStreamCodec::Hevc,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(2).unwrap(),
        sequence,
        9,
        ScreenGeometry::new(viewport, Some(size), 1.0, None, display, None).unwrap(),
        Bytes::from_static(&[1, 2, 3]),
    )
    .unwrap()
}

fn binary(chunk: &EncodedScreenChunk, companion: bool) -> Message {
    Message::binary(ScreenStreamWireCodec::encode_segments(chunk, companion, true).unwrap().materialized())
}

#[tokio::test]
async fn the_holder_sees_a_viewer_and_its_frames_keep_the_turn_they_declare() {
    let (stream, mut holder) = relayed().await;
    assert_eq!((holder.authorization.as_str(), holder.protocol.as_str()), ("Bearer secret-token", "0.12"));
    assert_eq!(holder.open["type"], "stream.open");
    assert_eq!(holder.open["deviceId"], "ios-simulator:example");
    assert_eq!((&holder.open["clientKind"], &holder.open["watch"]), (&json!("desktop"), &json!(true)));
    assert!(holder.open["clientInstanceId"].as_str().unwrap().starts_with("watch-relay-"));
    assert!(stream.stream_id.starts_with("stream-relay-"));
    assert_eq!(stream.device_id.as_str(), "ios-simulator:renamed");
    assert_eq!((stream.session_id.as_str(), stream.generation), ("session-of-holder", 4));
    assert_eq!(stream.codec, ScreenStreamCodec::Hevc);

    // Only what the holder's own viewers need: skipped.
    holder.say(json!({"type": "stream.ready"})).await;
    holder.say(json!({"type": "stream.somethingNew", "field": 1})).await;
    holder.socket.send(binary(&frame(5, Some(1)), false)).await.unwrap();
    holder.socket.send(binary(&frame(6, None), true)).await.unwrap();
    let Some(ScreenStreamEvent::Chunk(turned)) = stream.next().await.unwrap() else { panic!("no chunk") };
    let native = ScreenPixelSize::new(320, 640).unwrap();
    assert_eq!(turned.geometry.display, Some(ScreenDisplay::new(0, 1, None, native, 1).unwrap()));
    assert_eq!((turned.sequence, turned.payload.as_ref()), (5, [1, 2, 3].as_slice()));
    let Some(ScreenStreamEvent::Companion(companion)) = stream.next().await.unwrap() else { panic!("no companion") };
    assert_eq!((companion.sequence, companion.geometry.display), (6, None));

    stream.request_keyframe();
    let request = holder.socket.next().await.unwrap().unwrap().into_text().unwrap();
    let request: Value = serde_json::from_str(request.as_str()).unwrap();
    assert_eq!(request["type"], "stream.requestKeyframe");

    holder.say(json!({"type": "stream.closed"})).await;
    assert_eq!(stream.next().await, Ok(None));
    stream.close().await;
}

#[tokio::test]
async fn what_the_holder_answers_instead_of_opening_is_the_error_of_the_watch() {
    let answers = [
        (
            json!({
                "version": {"major": 0, "minor": 12}, "sequence": 1, "type": "stream.error", "correlationId": "request",
                "errorCode": "device_not_ready", "errorMessage": "The device is starting.", "retryable": true,
                "errorDetails": [{"key": "phase", "value": "boot"}],
            }),
            TrailError::new(TrailErrorCode::DeviceNotReady, "The device is starting.")
                .retryable(true)
                .detail("phase", "boot"),
        ),
        (
            json!({"type": "stream.keyframeRequested"}),
            TrailError::new(TrailErrorCode::ProtocolMismatch, "Holder sent an unexpected pre-open stream event.")
                .detail("type", "stream.keyframeRequested"),
        ),
    ];
    for (answer, expected) in answers {
        let (listener, endpoint) = listen().await;
        let holder = async {
            let mut holder = Holder::accept(listener).await;
            holder.say(answer).await;
            holder
        };
        let (error, _holder) = tokio::join!(opening_error(endpoint), holder);
        assert_eq!(error, WatchOpenError::Trail(expected));
    }
}

#[tokio::test]
async fn a_holder_that_cannot_be_reached_or_answers_nonsense_is_unreachable() {
    let (listener, endpoint) = listen().await;
    drop(listener);
    assert_eq!(opening_error(endpoint).await, WatchOpenError::Unreachable);

    let (listener, endpoint) = listen().await;
    let holder = async {
        let mut holder = Holder::accept(listener).await;
        holder.say(json!({"type": "stream.opened"})).await;
        holder
    };
    let (error, _holder) = tokio::join!(opening_error(endpoint), holder);
    assert_eq!(error, WatchOpenError::Unreachable);
}

/// The error `stream` ends with.
async fn ended(stream: ScreenStream) -> TrailError {
    let terminal = stream.next().await.unwrap_err();
    stream.close().await;
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    terminal.error
}

#[tokio::test]
async fn a_dropped_link_a_holder_error_and_a_bad_frame_end_the_watch() {
    let (stream, holder) = relayed().await;
    drop(holder);
    let dropped = ended(stream).await;
    assert_eq!((dropped.code, dropped.retryable), (TrailErrorCode::HostTransportUnavailable, true));
    assert_eq!(dropped.message, "The connection to the Trail that holds the device dropped.");

    let (stream, mut holder) = relayed().await;
    holder
        .say(json!({
            "version": {"major": 0, "minor": 12}, "sequence": 2, "type": "stream.error", "correlationId": "request",
            "streamId": "stream-of-holder", "deviceId": "ios-simulator:renamed", "sessionId": "session-of-holder",
            "generation": 4, "reason": "invalidated", "errorCode": "session_stale", "errorMessage": "It moved on.",
            "retryable": true,
        }))
        .await;
    let failed = ended(stream).await;
    assert_eq!(failed, TrailError::new(TrailErrorCode::SessionStale, "It moved on.").retryable(true));

    let (stream, mut holder) = relayed().await;
    holder.socket.send(Message::binary(vec![0; 50])).await.unwrap();
    let refused = ended(stream).await;
    let message = "Holder sent an invalid binary screen stream frame.";
    assert_eq!(refused, TrailError::new(TrailErrorCode::ProtocolMismatch, message));
}

#[tokio::test]
async fn closing_ends_a_read_in_flight_and_says_goodbye_to_the_holder() {
    let (stream, mut holder) = relayed().await;
    let stream = Arc::new(stream);
    let reading = tokio::spawn({
        let stream = stream.clone();
        async move { stream.next().await }
    });
    tokio::task::yield_now().await;
    tokio::time::timeout(LIMIT, stream.close()).await.unwrap();
    assert_eq!(tokio::time::timeout(LIMIT, reading).await.unwrap().unwrap(), Ok(None));
    let goodbye = tokio::time::timeout(LIMIT, holder.socket.next()).await.unwrap().unwrap().unwrap();
    let Message::Close(Some(frame)) = goodbye else { panic!("{goodbye:?}") };
    assert_eq!(frame.code, CloseCode::Normal);
    // Closed on this side: nothing is read or sent any more.
    stream.close().await;
    assert_eq!(stream.next().await, Ok(None));
}
