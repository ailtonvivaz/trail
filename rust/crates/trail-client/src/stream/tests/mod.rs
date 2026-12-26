//! A scripted daemon side of the screen stream: fake sockets, their factory and a clock that
//! records the sleeps it is asked for.

mod binary_codec;
mod protocol;
mod socket;
mod watch;

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use serde_json::{Value, json};
use tokio::sync::watch as tokio_watch;
use trail_api::{ClientKind, ProtocolVersion};
use trail_base::RuntimeClock;
use trail_base::testing::FakeRuntimeClock;

use super::*;
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

pub(super) const DEVICE_ID: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";

#[derive(Debug, Clone, Copy)]
pub(super) struct Identity {
    pub stream_id: &'static str,
    pub session_id: &'static str,
    pub generation: u64,
}

pub(super) const FIRST: Identity = Identity { stream_id: "stream-first", session_id: "session-first", generation: 7 };
pub(super) const SECOND: Identity = Identity { stream_id: "stream-second", ..FIRST };

pub(super) const OLD_VERSION: ProtocolVersion = ProtocolVersion { major: 0, minor: 1 };

pub(super) fn endpoint(version: ProtocolVersion) -> DaemonEndpoint {
    DaemonEndpoint {
        base_url: "http://127.0.0.1:43123".to_owned(),
        canonical_host: "127.0.0.1:43123".to_owned(),
        bearer_token: "a".repeat(64),
        daemon_boot_id: "daemon-stream-test".to_owned(),
        process_id: 42,
        protocol_version: version,
        client_name: None,
    }
}

pub(super) async fn open_with(
    factory: &Arc<FakeFactory>,
    clock: Arc<RecordingClock>,
    selector: &str,
    version: ProtocolVersion,
) -> TrailClientResult<ScreenStream> {
    ScreenStreamProtocol::open(
        endpoint(version),
        selector.to_owned(),
        ClientKind::Test,
        "stream-client-test".to_owned(),
        false,
        factory.clone(),
        clock,
    )
    .await
}

pub(super) async fn open_stream(factory: &Arc<FakeFactory>) -> TrailClientResult<ScreenStream> {
    open_with(factory, Arc::default(), DEVICE_ID, OLD_VERSION).await
}

pub(super) async fn open_socket(socket: &Arc<FakeSocket>) -> ScreenStream {
    open_stream(&FakeFactory::sockets([socket])).await.unwrap()
}

pub(super) fn chunk(
    kind: ScreenStreamChunkKind,
    sequence: u64,
    epoch: u64,
    codec: ScreenStreamCodec,
) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        kind,
        codec,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(epoch).unwrap(),
        sequence,
        sequence * 1_000,
        ScreenStreamGeometry::new(1_290, 2_796, None).unwrap(),
        vec![0, 0, 0, 1, sequence as u8],
    )
    .unwrap()
}

pub(super) fn frame(kind: ScreenStreamChunkKind, sequence: u64) -> Vec<u8> {
    ScreenStreamBinaryCodec::encode(&chunk(kind, sequence, 1, ScreenStreamCodec::H264)).unwrap().to_vec()
}

pub(super) fn media(bytes: Vec<u8>) -> Step {
    Step::Binary(Bytes::from(bytes))
}

pub(super) fn statistics() -> Value {
    let histogram = json!({
        "sampleCount": 1,
        "totalNanoseconds": 1_000,
        "maximumNanoseconds": 1_000,
        "cumulativeBucketCounts": vec![1; 15],
    });
    json!({
        "sampledAtMonotonicNanoseconds": 12_000,
        "epoch": 1,
        "producer": {
            "capturedFrameCount": 10, "coalescedFrameCount": 1, "producerDroppedFrameCount": 0,
            "encodedFrameCount": 9, "keyframeCount": 1, "encodedByteCount": 4_096,
            "stablePixelCopyCount": 9, "stablePixelCopiedByteCount": 40_960,
            "encodedPayloadMaterializationCount": 9, "encodedPayloadMaterializedByteCount": 4_096,
            "activeSourceCount": 1, "activeEncoderCount": 1, "activeSubscriberCount": 1,
            "registeredFramebufferCallbackCount": 1, "encodeInFlightCount": 0, "pendingFrameCount": 0,
            "captureToEncodeStartNanoseconds": histogram, "encodeNanoseconds": histogram,
        },
        "subscriber": {
            "droppedFrameCount": 2, "resynchronizationCount": 1, "bufferedChunkCount": 0,
            "bufferedByteCount": 0, "awaitingKeyframeCount": 0, "queueNanoseconds": histogram,
            "firstSynchronizationPointNanoseconds": histogram,
        },
        "transport": {
            "writtenMediaCount": 9, "writtenMediaByteCount": 4_096, "wirePayloadMaterializationCount": 0,
            "wirePayloadMaterializedByteCount": 0, "bufferedElementCount": 0, "bufferedByteCount": 0,
            "writeInFlightCount": 0, "pendingSendCount": 0, "activeStreamTaskCount": 1,
            "queueNanoseconds": histogram, "writeNanoseconds": histogram,
        },
    })
}

/// A text event of the daemon; `fields` are added to (or replace) the common ones. A
/// `stream.error` carries the fenced identity only when `fields` has a `reason`.
pub(super) fn event(
    identity: Identity,
    version: ProtocolVersion,
    sequence: u64,
    kind: &str,
    correlation_id: &str,
    fields: Value,
) -> String {
    let mut event = json!({
        "version": { "major": version.major, "minor": version.minor },
        "sequence": sequence,
        "type": kind,
        "correlationId": correlation_id,
    });
    let object = event.as_object_mut().unwrap();
    if kind != "stream.error" || fields.get("reason").is_some() {
        object.insert("streamId".into(), identity.stream_id.into());
        object.insert("deviceId".into(), DEVICE_ID.into());
        object.insert("sessionId".into(), identity.session_id.into());
        object.insert("generation".into(), identity.generation.into());
    }
    if kind == "stream.opened" {
        object.insert("codec".into(), "h264".into());
        object.insert("format".into(), "avcc".into());
    }
    if let Value::Object(fields) = fields {
        object.extend(fields);
    }
    event.to_string()
}

pub(super) fn text(sequence: u64, kind: &str, correlation_id: &str, fields: Value) -> Step {
    Step::Text(event(FIRST, OLD_VERSION, sequence, kind, correlation_id, fields))
}

pub(super) fn disconnect() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "connection lost").retryable(true)
}

#[derive(Debug, Clone)]
pub(super) enum Step {
    Text(String),
    Binary(Bytes),
    Failure(TrailClientError),
}

#[derive(Default)]
struct SocketState {
    inbound: VecDeque<Step>,
    sent: Vec<Value>,
    closes: usize,
    receive_calls: usize,
    next_control_sequence: u64,
}

impl SocketState {
    fn deliver(&mut self, step: Step) {
        if let Step::Text(text) = &step
            && let Some(sequence) = serde_json::from_str::<Value>(text).unwrap()["sequence"].as_u64()
        {
            self.next_control_sequence = self.next_control_sequence.max(sequence + 1);
        }
        self.inbound.push_back(step);
    }
}

pub(super) struct FakeSocket {
    identity: Identity,
    after_open: Vec<Step>,
    /// The answer to `stream.open`: event type and the fields it adds.
    open_response: (&'static str, Value),
    version: ProtocolVersion,
    acknowledge_controls: bool,
    control_send_failure: Option<TrailClientError>,
    resumes_receiver_on_close: bool,
    media_before_close: Vec<Step>,
    pointer_rejection: Option<Value>,
    state: tokio_watch::Sender<SocketState>,
}

impl Default for FakeSocket {
    fn default() -> Self {
        Self {
            identity: FIRST,
            after_open: Vec::new(),
            open_response: ("stream.opened", json!({})),
            version: OLD_VERSION,
            acknowledge_controls: true,
            control_send_failure: None,
            resumes_receiver_on_close: true,
            media_before_close: Vec::new(),
            pointer_rejection: None,
            state: tokio_watch::Sender::new(SocketState { next_control_sequence: 2, ..SocketState::default() }),
        }
    }
}

impl FakeSocket {
    pub fn with(configure: impl FnOnce(&mut Self)) -> Arc<Self> {
        let mut socket = Self::default();
        configure(&mut socket);
        Arc::new(socket)
    }

    pub fn after_open(steps: impl IntoIterator<Item = Step>) -> Arc<Self> {
        Self::with(|socket| socket.after_open = steps.into_iter().collect())
    }

    pub fn sent(&self) -> Vec<Value> {
        self.state.borrow().sent.clone()
    }

    pub fn sent_of(&self, kind: &str) -> Vec<Value> {
        self.sent().into_iter().filter(|envelope| envelope["type"] == kind).collect()
    }

    pub fn close_count(&self) -> usize {
        self.state.borrow().closes
    }

    pub fn receive_count(&self) -> usize {
        self.state.borrow().receive_calls
    }

    pub fn enqueue(&self, step: Step) {
        self.state.send_modify(|state| state.deliver(step));
    }

    pub async fn wait_until_receive_count(&self, count: usize) {
        self.state.subscribe().wait_for(|state| state.receive_calls >= count).await.unwrap();
    }

    pub async fn wait_until_closed(&self) {
        self.state.subscribe().wait_for(|state| state.closes > 0).await.unwrap();
    }

    fn acknowledge(&self, kind: &str, request_id: &str, fields: Value) {
        self.state.send_modify(|state| {
            let sequence = state.next_control_sequence;
            state.deliver(Step::Text(event(self.identity, self.version, sequence, kind, request_id, fields)));
        });
    }
}

#[async_trait]
impl ScreenStreamSocket for FakeSocket {
    async fn send(&self, text: String) -> TrailClientResult<()> {
        if self.close_count() > 0 {
            return Err(TrailClientError::new(TrailClientErrorCode::Cancelled, "closed"));
        }
        let envelope: Value = serde_json::from_str(&text).unwrap();
        self.state.send_modify(|state| state.sent.push(envelope.clone()));
        let kind = envelope["type"].as_str().unwrap();
        let request_id = envelope["requestId"].as_str().unwrap();
        if kind == "stream.open" {
            let (response, fields) = self.open_response.clone();
            let opened = event(self.identity, self.version, 1, response, request_id, fields);
            self.state.send_modify(|state| {
                state.deliver(Step::Text(opened));
                for step in &self.after_open {
                    state.deliver(step.clone());
                }
            });
            return Ok(());
        }
        if kind == "stream.close" {
            // Frames the daemon wrote before it read the close overtake its acknowledgement.
            for step in &self.media_before_close {
                self.enqueue(step.clone());
            }
            self.acknowledge("stream.closed", request_id, json!({ "reason": "clientRequest" }));
            return Ok(());
        }
        if let Some(failure) = &self.control_send_failure {
            return Err(failure.clone());
        }
        if !self.acknowledge_controls {
            return Ok(());
        }
        let pointer = || {
            let phases: Vec<&str> =
                envelope["contacts"].as_array().unwrap().iter().map(|c| c["phase"].as_str().unwrap()).collect();
            json!({
                "gestureId": envelope["gestureId"],
                "gestureSequence": envelope["gestureSequence"],
                "phase": phases[0],
            })
        };
        match kind {
            "stream.requestKeyframe" => self.acknowledge("stream.keyframeRequested", request_id, json!({})),
            "ping" => {
                let sent = envelope["clientSentAtMonotonicNanoseconds"].as_u64().unwrap();
                self.acknowledge(
                    "stream.pong",
                    request_id,
                    json!({
                        "clientSentAtMonotonicNanoseconds": sent,
                        "serverReceivedAtMonotonicNanoseconds": sent + 1,
                        "serverSentAtMonotonicNanoseconds": sent + 2,
                    }),
                );
            }
            "stream.pointer" => match &self.pointer_rejection {
                Some(rejection) => {
                    let mut fields = pointer();
                    fields.as_object_mut().unwrap().extend(rejection.as_object().unwrap().clone());
                    self.acknowledge("stream.pointerRejected", request_id, fields);
                }
                None => self.acknowledge("stream.pointerAccepted", request_id, pointer()),
            },
            "stream.command" => {
                self.acknowledge("stream.commandAccepted", request_id, json!({ "command": envelope["command"] }));
            }
            other => panic!("unexpected control {other}"),
        }
        Ok(())
    }

    async fn receive(&self) -> TrailClientResult<ScreenStreamSocketMessage> {
        self.state.send_modify(|state| state.receive_calls += 1);
        let mut changes = self.state.subscribe();
        let resumes = self.resumes_receiver_on_close;
        changes.wait_for(|state| !state.inbound.is_empty() || (resumes && state.closes > 0)).await.unwrap();
        let mut step = None;
        self.state.send_modify(|state| step = state.inbound.pop_front());
        match step {
            Some(Step::Text(text)) => Ok(ScreenStreamSocketMessage::Text(text)),
            Some(Step::Binary(data)) => Ok(ScreenStreamSocketMessage::Binary(data)),
            Some(Step::Failure(error)) => Err(error),
            None => {
                Err(TrailClientError::new(TrailClientErrorCode::Cancelled, "The fake screen stream socket closed."))
            }
        }
    }

    async fn close(&self) {
        self.state.send_if_modified(|state| {
            let first = state.closes == 0;
            state.closes = 1;
            first
        });
    }
}

pub(super) enum Action {
    Socket(Arc<FakeSocket>),
    Failure(TrailClientError),
}

pub(super) struct FakeFactory {
    actions: Mutex<VecDeque<Action>>,
    endpoints: Mutex<Vec<DaemonEndpoint>>,
}

impl FakeFactory {
    pub fn new(actions: impl IntoIterator<Item = Action>) -> Arc<Self> {
        Arc::new(Self { actions: Mutex::new(actions.into_iter().collect()), endpoints: Mutex::default() })
    }

    pub fn sockets<'a>(sockets: impl IntoIterator<Item = &'a Arc<FakeSocket>>) -> Arc<Self> {
        Self::new(sockets.into_iter().map(|socket| Action::Socket(socket.clone())))
    }

    pub fn connect_count(&self) -> usize {
        self.endpoints.lock().unwrap().len()
    }

    pub fn requested_versions(&self) -> Vec<ProtocolVersion> {
        self.endpoints.lock().unwrap().iter().map(|endpoint| endpoint.protocol_version).collect()
    }
}

#[async_trait]
impl ScreenStreamSocketFactory for FakeFactory {
    async fn connect(
        &self,
        endpoint: &DaemonEndpoint,
        _timeout_nanoseconds: u64,
    ) -> TrailClientResult<Arc<dyn ScreenStreamSocket>> {
        self.endpoints.lock().unwrap().push(endpoint.clone());
        match self.actions.lock().unwrap().pop_front() {
            Some(Action::Socket(socket)) => Ok(socket),
            Some(Action::Failure(error)) => Err(error),
            None => Err(TrailClientError::new(TrailClientErrorCode::Internal, "No fake socket action")),
        }
    }
}

/// A fake clock that moves itself to the end of every sleep and remembers how long each was.
pub(super) struct RecordingClock {
    clock: FakeRuntimeClock,
    sleeps: Mutex<Vec<u64>>,
}

impl Default for RecordingClock {
    fn default() -> Self {
        Self { clock: FakeRuntimeClock::new(0), sleeps: Mutex::default() }
    }
}

impl RecordingClock {
    pub fn sleeps(&self) -> Vec<u64> {
        self.sleeps.lock().unwrap().clone()
    }

    pub fn advance(&self, nanoseconds: u64) {
        self.clock.advance_to(self.clock.now() + nanoseconds);
    }
}

#[async_trait]
impl RuntimeClock for RecordingClock {
    fn now(&self) -> u64 {
        self.clock.now()
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        self.sleeps.lock().unwrap().push(deadline_nanoseconds.saturating_sub(self.clock.now()));
        if deadline_nanoseconds > self.clock.now() {
            self.clock.advance_to(deadline_nanoseconds);
        }
    }
}
