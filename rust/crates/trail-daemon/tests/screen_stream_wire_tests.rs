//! `/v0/screen-streams` apart from its socket: the open, the media and its order, the controls,
//! the errors and how each ends the stream, on a fake device's Session.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use hyper::body::Bytes;
use serde_json::{Value, json};
use tokio::sync::Notify;
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon::transport::{
    DaemonScreenStreamDurationHistogramSnapshot, DaemonScreenStreamOutboundMailbox,
    DaemonScreenStreamTransportStatisticsSnapshot,
};
use trail_daemon::wire::{
    DaemonScreenStreamCloseDisposition, DaemonScreenStreamMediaError, DaemonScreenStreamOutbound,
    DaemonScreenStreamWireSession, DaemonScreenStreamWireSessionOptions, ScreenStreamWireCodec,
};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::SessionHoldReleaseReason;
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceFoldDrive, DeviceFoldState, DeviceObservedState, DevicePose,
};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, InputResolution, InputResolutionMethod, InteractivePointerEvent,
    InteractivePointerPhase, NormalizedPoint, PhysicalInputAction, PlatformActionResult, PlatformInputAction,
    PlatformScreenshot, PlatformVisualObservationSubscription, PlatformVisualSample, ScreenGeometry, ScreenPixelSize,
    ScreenRect, ScreenStreamEpoch, SessionClaimKind, SessionClientKind, SessionLifecycleState, SessionOwnerRequest,
    visual_observation_limits,
};
use trail_session::testing::{
    FakeFoldFixture, FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter,
    FakeSessionStage,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec,
    ScreenStreamDurationHistogram, ScreenStreamEvent, ScreenStreamFormat, ScreenStreamLimits,
    ScreenStreamProducerStatistics, ScreenStreamStatistics, ScreenStreamSubscriberStatistics, ScreenStreamTerminal,
    ScreenStreamTransportStatistics,
};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct SubscriptionState {
    rates: Vec<Option<u8>>,
    events: VecDeque<ScreenStreamEvent>,
    cancelled: bool,
    cancel_count: usize,
    keyframe_request_count: usize,
    terminal: Option<ScreenStreamTerminal>,
}

/// A stream that hands out its events, then waits until it is cancelled; a terminal is thrown on
/// the first read.
struct TestSubscription {
    state: Mutex<SubscriptionState>,
    changed: Notify,
    codec: ScreenStreamCodec,
}

impl TestSubscription {
    fn new(events: Vec<ScreenStreamEvent>) -> Arc<Self> {
        Self::with(events, None, ScreenStreamCodec::H264)
    }

    fn with(
        events: Vec<ScreenStreamEvent>,
        terminal: Option<ScreenStreamTerminal>,
        codec: ScreenStreamCodec,
    ) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(SubscriptionState { events: events.into(), terminal, ..SubscriptionState::default() }),
            changed: Notify::new(),
            codec,
        })
    }

    fn cancel_count(&self) -> usize {
        lock(&self.state).cancel_count
    }

    fn keyframe_request_count(&self) -> usize {
        lock(&self.state).keyframe_request_count
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for TestSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        if let Some(terminal) = lock(&self.state).terminal.take() {
            return Err(terminal);
        }
        loop {
            let changed = self.changed.notified();
            {
                let mut state = lock(&self.state);
                if state.cancelled {
                    return Ok(None);
                }
                if let Some(event) = state.events.pop_front() {
                    return Ok(Some(event));
                }
            }
            changed.await;
        }
    }

    fn request_keyframe(&self) {
        lock(&self.state).keyframe_request_count += 1;
    }

    fn set_rate(&self, maximum_per_second: Option<u8>) {
        lock(&self.state).rates.push(maximum_per_second);
    }

    fn cancel(&self) {
        {
            let mut state = lock(&self.state);
            if state.cancelled {
                return;
            }
            state.cancelled = true;
            state.cancel_count += 1;
        }
        self.changed.notify_waiters();
    }

    fn codec(&self) -> ScreenStreamCodec {
        self.codec
    }
}

#[derive(Default)]
struct VisualState {
    index: usize,
    cancelled: bool,
    cancel_count: usize,
}

/// A visual subscription that hands out its samples in order, repeating the last.
struct TestVisualSubscription {
    samples: Vec<PlatformVisualSample>,
    state: Mutex<VisualState>,
}

impl TestVisualSubscription {
    fn new(samples: Vec<PlatformVisualSample>) -> Arc<Self> {
        Arc::new(Self { samples, state: Mutex::default() })
    }

    fn cancel_count(&self) -> usize {
        lock(&self.state).cancel_count
    }
}

#[async_trait]
impl PlatformVisualObservationSubscription for TestVisualSubscription {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        let mut state = lock(&self.state);
        if state.cancelled {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "The test visual sample script was cancelled."));
        }
        let Some(last) = self.samples.len().checked_sub(1) else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The test visual sample script is empty."));
        };
        let sample = self.samples[state.index.min(last)].clone();
        state.index += 1;
        Ok(sample)
    }

    fn cancel(&self) {
        let mut state = lock(&self.state);
        if !state.cancelled {
            state.cancelled = true;
            state.cancel_count += 1;
        }
    }
}

fn visual_sample(fill: u8, sequence: u64) -> PlatformVisualSample {
    PlatformVisualSample::new(
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        100 + sequence,
        geometry(),
        vec![fill; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap()
}

/// What the fake device has besides its stream.
#[derive(Default)]
struct Setup {
    input: Option<FakeInputFixture>,
    fold: Option<Arc<FakeFoldFixture>>,
    visual: Option<Arc<dyn PlatformVisualObservationSubscription>>,
    android: bool,
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    application: Arc<DaemonApplication>,
    clock: Arc<FakeRuntimeClock>,
    _home: tempfile::TempDir,
}

impl Fixture {
    fn device_id(&self) -> &str {
        self.device.device_id.as_str()
    }

    fn wire(&self, connection_id: &str) -> DaemonScreenStreamWireSession {
        DaemonScreenStreamWireSession::new(DaemonScreenStreamWireSessionOptions::new(
            self.application.clone(),
            connection_id,
            ProtocolVersion::CURRENT,
        ))
        .unwrap()
    }

    async fn shut_down(&self) {
        self.application.begin_shutdown().await;
    }

    fn only_session(&self) -> trail_runtime::SessionSnapshot {
        self.application.session_snapshots().unwrap().into_iter().next().expect("no Session")
    }
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

fn fixture(subscription: Arc<TestSubscription>) -> Fixture {
    fixture_with(subscription, Setup::default())
}

fn fixture_with(subscription: Arc<TestSubscription>, setup: Setup) -> Fixture {
    let (namespace, adapter_id) = if setup.android {
        (DeviceNamespace::AndroidEmulator, "fake-android-emulator")
    } else {
        (DeviceNamespace::IosSimulator, "fake-ios-simulator")
    };
    let device_id = DeviceId::new(namespace, "daemon-stream").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Stream iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some("daemon-stream-boot".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 200, 0, 0, 1, 144];
    let screenshot = PlatformScreenshot::new(png, geometry(), "a".repeat(64)).unwrap();
    let mut output = FakeOutputFixture::new(geometry(), screenshot, HashMap::new());
    output.screen_stream_subscription = Some(subscription);
    output.visual_observation_subscription = setup.visual;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        adapter_id,
        namespace,
        vec![device.clone()],
        Some(output),
        setup.input,
        setup.fold,
    ));
    let clock = Arc::new(FakeRuntimeClock::new(100));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-stream-wire", vec![adapter.clone()]);
    configuration.clock = clock.clone();
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    configuration.stream_clock = clock.clone();
    let application = DaemonApplication::new(configuration);
    Fixture { device, adapter, application, clock, _home: home }
}

/// A physical action's result at `(x, y)`.
fn action_result_at(x: f64, y: f64) -> PlatformActionResult {
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(NormalizedPoint::new(x, y).unwrap());
    resolution.geometry = Some(geometry());
    PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 1,
        dispatch_nanoseconds: 2,
        touches: Vec::new(),
    }
}

/// A result that resolves no point, as a system key's does.
fn bare_action_result() -> PlatformActionResult {
    PlatformActionResult {
        resolution: Some(InputResolution::new(InputResolutionMethod::ExplicitPoint)),
        resolution_nanoseconds: 1,
        dispatch_nanoseconds: 2,
        touches: Vec::new(),
    }
}

fn record_into(
    received: &Arc<Mutex<Vec<InteractivePointerEvent>>>,
) -> impl Fn(&InteractivePointerEvent) -> TrailResult<()> + Send + Sync + 'static {
    let received = received.clone();
    move |event| {
        lock(&received).push(event.clone());
        Ok(())
    }
}

/// An input that records every interactive frame and expects no finite action.
fn recording_pointer(received: &Arc<Mutex<Vec<InteractivePointerEvent>>>) -> FakeInputFixture {
    FakeInputFixture::with_operation(|_| Err(TrailError::new(TrailErrorCode::Internal, "No finite action expected.")))
        .with_interactive_pointer(record_into(received))
}

/// Each physical command the input performs, as `name` or `name:value`.
fn command_name(action: &PlatformInputAction) -> String {
    match action {
        PlatformInputAction::Physical(PhysicalInputAction::TypeFocused { text }) => format!("type:{text}"),
        PlatformInputAction::Physical(PhysicalInputAction::Home) => "home".to_owned(),
        PlatformInputAction::Physical(PhysicalInputAction::Back { best_effort }) => format!("back:{best_effort}"),
        PlatformInputAction::Physical(PhysicalInputAction::AppSwitcher) => "appSwitcher".to_owned(),
        PlatformInputAction::Physical(PhysicalInputAction::Shake) => "shake".to_owned(),
        _ => "unexpected".to_owned(),
    }
}

fn claim_kinds(fixture: &Fixture) -> Vec<SessionClaimKind> {
    fixture.only_session().claims.iter().map(|claim| claim.kind).collect()
}

async fn open_stream(fixture: &Fixture, wire: &DaemonScreenStreamWireSession) {
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap().expect("no stream.opened");
    wire.mark_opened_event_enqueued();
}

fn chunk(kind: ScreenStreamChunkKind, sequence: u64, payload: &[u8]) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        kind,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        100,
        geometry(),
        Bytes::copy_from_slice(payload),
    )
    .unwrap()
}

fn open_text(device_id: &str, watch: bool) -> String {
    let mut open = json!({
        "type": "stream.open",
        "requestId": "request-open",
        "deviceId": device_id,
        "clientKind": "test",
        "clientInstanceId": if watch { "daemon-stream-watcher" } else { "daemon-stream-tests" },
    });
    if watch {
        open["watch"] = json!(true);
    }
    open.to_string()
}

fn control_text(message_type: &str, request_id: &str) -> String {
    match message_type {
        "ping" => json!({"type": "ping", "requestId": request_id, "clientSentAtMonotonicNanoseconds": 42}),
        _ => json!({"type": message_type, "requestId": request_id}),
    }
    .to_string()
}

/// A frame with one entry per finger: `(id, phase, x)`, every finger at y 0.5.
fn pointer_frame_text(request_id: &str, gesture_id: &str, sequence: u64, fingers: &[(i32, &str, f64)]) -> String {
    let contacts: Vec<Value> =
        fingers.iter().map(|(id, phase, x)| json!({"id": id, "phase": phase, "point": {"x": x, "y": 0.5}})).collect();
    json!({
        "type": "stream.pointer",
        "requestId": request_id,
        "gestureId": gesture_id,
        "gestureSequence": sequence,
        "contacts": contacts,
    })
    .to_string()
}

/// A one-finger frame (contact 0).
fn pointer_text(request_id: &str, gesture_id: &str, sequence: u64, phase: &str, x: f64, y: f64) -> String {
    json!({
        "type": "stream.pointer",
        "requestId": request_id,
        "gestureId": gesture_id,
        "gestureSequence": sequence,
        "contacts": [{"id": 0, "phase": phase, "point": {"x": x, "y": y}}],
    })
    .to_string()
}

fn command_text(request_id: &str, command: &str, fields: Value) -> String {
    let mut text = json!({"type": "stream.command", "requestId": request_id, "command": command});
    if let (Some(text), Value::Object(fields)) = (text.as_object_mut(), fields) {
        text.extend(fields);
    }
    text.to_string()
}

fn text_event(outbound: &DaemonScreenStreamOutbound) -> Value {
    match outbound {
        DaemonScreenStreamOutbound::Text { text, .. } => serde_json::from_str(text).unwrap(),
        other => panic!("expected a text event, got {other:?}"),
    }
}

async fn answer(wire: &DaemonScreenStreamWireSession, text: &str) -> Value {
    text_event(&wire.receive_text(text).await.unwrap().expect("no answer"))
}

async fn consume_terminal(wire: &DaemonScreenStreamWireSession) -> Value {
    match wire.next_media().await {
        Err(DaemonScreenStreamMediaError::Terminal(terminal)) => {
            text_event(&wire.media_failed(&terminal).await.unwrap().expect("no terminal event"))
        }
        other => panic!("expected a stream terminal, got {other:?}"),
    }
}

#[tokio::test]
async fn stream_opened_announces_the_codec_the_subscription_carries() {
    let fixture = fixture(TestSubscription::with(Vec::new(), None, ScreenStreamCodec::Hevc));
    let wire = fixture.wire("stream-connection");
    let opened = answer(&wire, &open_text(fixture.device_id(), false)).await;
    assert_eq!(opened["type"], "stream.opened");
    assert_eq!(opened["codec"], "hevc");
    assert_eq!(opened["format"], "avcc");
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_stream_opened_by_an_older_remote_app_speaks_that_apps_version() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let options = DaemonScreenStreamWireSessionOptions::new(
        fixture.application.clone(),
        "stream-connection",
        ProtocolVersion::MINIMUM,
    );
    let wire = DaemonScreenStreamWireSession::new(options).unwrap();
    let opened = answer(&wire, &open_text(fixture.device_id(), false)).await;
    assert_eq!(opened["type"], "stream.opened");
    assert_eq!(opened["version"], json!({"major": 0, "minor": 5}));
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn open_media_keyframe_ping_and_close_share_one_owned_session() {
    let media = chunk(ScreenStreamChunkKind::Keyframe, 1, &[1, 2, 3]);
    let subscription = TestSubscription::new(vec![ScreenStreamEvent::Chunk(media.clone())]);
    let fixture = fixture(subscription.clone());
    let wire = fixture.wire("stream-connection");

    let opened = answer(&wire, &open_text(fixture.device_id(), false)).await;
    assert_eq!(opened["type"], "stream.opened");
    assert_eq!(opened["sequence"], 1);
    assert_eq!(opened["version"], json!({"major": 0, "minor": ProtocolVersion::CURRENT.minor}));
    assert_eq!(opened["correlationId"], "request-open");
    assert_eq!(opened["deviceId"], fixture.device_id());
    assert!(opened["streamId"].is_string());
    assert_eq!(opened["codec"], "h264");
    assert_eq!(opened["format"], "avcc");
    wire.mark_opened_event_enqueued();

    let Some(DaemonScreenStreamOutbound::Binary(segments)) = wire.next_media().await.unwrap() else {
        panic!("expected an encoded binary chunk");
    };
    let decoded = ScreenStreamWireCodec::decode(&segments.materialized()).unwrap();
    assert_eq!(decoded.kind, media.kind);
    assert_eq!(decoded.codec, media.codec);
    assert_eq!(decoded.format, media.format);
    assert_eq!(decoded.epoch, media.epoch);
    assert_eq!(decoded.sequence, media.sequence);
    assert_eq!(decoded.captured_at_monotonic_nanoseconds, media.captured_at_monotonic_nanoseconds);
    assert_eq!(decoded.geometry.pixel_size, media.geometry.pixel_size);
    assert_eq!(decoded.payload, media.payload);

    let keyframe = answer(&wire, &control_text("stream.requestKeyframe", "request-keyframe")).await;
    assert_eq!(keyframe["type"], "stream.keyframeRequested");
    assert_eq!(keyframe["correlationId"], "request-keyframe");
    assert_eq!(keyframe["sequence"], 2);
    assert_eq!(subscription.keyframe_request_count(), 1);

    // A rate has no answer and takes no event number.
    let slow = json!({"type": "stream.setRate", "requestId": "rate-1", "maximumFramesPerSecond": 1}).to_string();
    assert!(wire.receive_text(&slow).await.unwrap().is_none());
    assert!(wire.receive_text(&control_text("stream.setRate", "rate-2")).await.unwrap().is_none());
    assert_eq!(lock(&subscription.state).rates, [Some(1), None]);

    let pong = answer(&wire, &control_text("ping", "request-ping")).await;
    assert_eq!(pong["type"], "stream.pong");
    assert_eq!(pong["clientSentAtMonotonicNanoseconds"], 42);
    assert_eq!(pong["serverReceivedAtMonotonicNanoseconds"], 100);
    assert_eq!(pong["serverSentAtMonotonicNanoseconds"], 100);

    let closed = wire.receive_text(&control_text("stream.close", "request-close")).await.unwrap().unwrap();
    assert!(closed.is_terminal());
    let closed = text_event(&closed);
    assert_eq!(closed["type"], "stream.closed");
    assert_eq!(closed["reason"], "clientRequest");
    assert_eq!(closed["generation"], opened["generation"]);
    assert_eq!(subscription.cancel_count(), 1);
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::Normal);
    assert!(wire.disconnect().await.is_none());

    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn the_companion_panels_chunks_are_tagged() {
    let lit = chunk(ScreenStreamChunkKind::Keyframe, 1, &[1]);
    let companion = chunk(ScreenStreamChunkKind::Keyframe, 1, &[2]);
    let fixture = fixture(TestSubscription::new(vec![
        ScreenStreamEvent::Companion(companion.clone()),
        ScreenStreamEvent::Chunk(lit),
    ]));
    let wire = fixture.wire("stream-connection");
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap();
    wire.mark_opened_event_enqueued();

    let Some(DaemonScreenStreamOutbound::Binary(first)) = wire.next_media().await.unwrap() else {
        panic!("expected the companion's chunk");
    };
    let first = ScreenStreamWireCodec::decode_tagged(&first.materialized()).unwrap();
    assert!(first.companion);
    assert_eq!(first.chunk.payload, companion.payload);
    let Some(DaemonScreenStreamOutbound::Binary(second)) = wire.next_media().await.unwrap() else {
        panic!("expected the lit panel's chunk");
    };
    assert!(!ScreenStreamWireCodec::decode_tagged(&second.materialized()).unwrap().companion);
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn opened_is_enqueued_before_the_configuration_and_the_first_idr() {
    let configuration = chunk(ScreenStreamChunkKind::Configuration, 1, &[1]);
    let keyframe = chunk(ScreenStreamChunkKind::Keyframe, 2, &[2]);
    let fixture = fixture(TestSubscription::new(vec![
        ScreenStreamEvent::Chunk(configuration),
        ScreenStreamEvent::Chunk(keyframe),
    ]));
    let wire = Arc::new(fixture.wire("ordered-stream"));
    let mailbox = DaemonScreenStreamOutboundMailbox::new(
        1,
        ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES,
        None,
        |message: &DaemonScreenStreamOutbound| match message {
            DaemonScreenStreamOutbound::Text { text, .. } => text.len(),
            DaemonScreenStreamOutbound::Binary(segments) => segments.byte_count(),
            DaemonScreenStreamOutbound::BinarySynchronizationPoint { configuration, keyframe } => {
                configuration.byte_count() + keyframe.byte_count()
            }
        },
        |_| 0,
        DaemonScreenStreamOutboundMailbox::<DaemonScreenStreamOutbound>::DEFAULT_MAXIMUM_WAITING_SENDERS,
        Arc::new(FakeRuntimeClock::new(0)),
    );
    let first_media = tokio::spawn({
        let wire = wire.clone();
        async move { wire.next_media().await }
    });

    let opened = wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap().unwrap();
    assert!(mailbox.send(opened).await);
    assert_eq!(text_event(&mailbox.next().await.unwrap())["type"], "stream.opened");
    assert!(!first_media.is_finished(), "media went out before stream.opened");
    wire.mark_opened_event_enqueued();
    let synchronization_point = first_media.await.unwrap().unwrap().unwrap();
    assert!(mailbox.send(synchronization_point).await);
    mailbox.did_write();

    let Some(DaemonScreenStreamOutbound::BinarySynchronizationPoint { configuration, keyframe }) = mailbox.next().await
    else {
        panic!("expected one admission for the configuration and its IDR");
    };
    mailbox.did_write();
    let decode = |segments: &trail_daemon::wire::ScreenStreamWireSegments| {
        ScreenStreamWireCodec::decode(&segments.materialized()).unwrap().kind
    };
    assert_eq!(decode(&configuration), ScreenStreamChunkKind::Configuration);
    assert_eq!(decode(&keyframe), ScreenStreamChunkKind::Keyframe);
    wire.disconnect().await;
    mailbox.finish();
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_configuration_without_its_paired_idr_ends_the_stream_as_a_producer_failure() {
    let configuration = chunk(ScreenStreamChunkKind::Configuration, 1, &[1]);
    let stray = chunk(ScreenStreamChunkKind::Delta, 3, &[3]);
    let fixture =
        fixture(TestSubscription::new(vec![ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(stray)]));
    let wire = fixture.wire("unpaired-configuration");
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap();
    wire.mark_opened_event_enqueued();
    let terminal = consume_terminal(&wire).await;
    assert_eq!(terminal["type"], "stream.error");
    assert_eq!(terminal["errorCode"], "internal");
    assert_eq!(terminal["errorMessage"], "The Runtime emitted a decoder configuration without its paired IDR.");
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::UnexpectedServerError);
    fixture.shut_down().await;
}

#[tokio::test]
async fn daemon_shutdown_cancels_the_stream_and_releases_its_session_exactly_once() {
    let subscription = TestSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone());
    let wire = fixture.wire("shutdown-stream");
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap().unwrap();

    fixture.shut_down().await;
    assert_eq!(subscription.cancel_count(), 1);
    let release = wire.cancel().await.expect("no release");
    assert_eq!(release.reason, SessionHoldReleaseReason::DaemonShutdown);
    assert_eq!(subscription.cancel_count(), 1);
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

#[tokio::test]
async fn a_peer_disconnect_during_the_bootstrap_releases_the_late_session_exactly_once() {
    let subscription = TestSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone());
    let stream_barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    stream_barrier.close();
    let wire = Arc::new(fixture.wire("disconnecting-open"));
    let opening = tokio::spawn({
        let wire = wire.clone();
        let text = open_text(fixture.device_id(), false);
        async move { wire.receive_text(&text).await }
    });
    stream_barrier.wait_for_arrivals(1).await;
    assert!(wire.disconnect().await.is_none());
    stream_barrier.open();

    assert!(opening.await.unwrap().unwrap().is_none());
    // The Runtime's open runs to its end and the late stream is closed once.
    assert_eq!(subscription.cancel_count(), 1);
    // Releasing the stream's lease keeps the Runtime's warm Session: ownership, not the adapter's
    // residency, is what must not leak.
    assert_eq!(fixture.adapter.active_session_count(), 1);
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_identified_opening_closes_at_once_and_emits_an_active_error_while_its_ping_waits() {
    let subscription = TestSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone());
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Test,
        "daemon-stream-tests",
        "screen.stream.ping-barrier-prime",
        "prime-identified-opening",
        None,
    )
    .unwrap();
    fixture.application.probe_session(&fixture.device.device_id, &owner).await.unwrap();
    let ping_barrier = fixture.adapter.barrier(FakeSessionStage::Ping);
    let stream_barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    stream_barrier.close();
    let wire = Arc::new(fixture.wire("identified-opening-overload"));
    let opening = tokio::spawn({
        let wire = wire.clone();
        let text = open_text(fixture.device_id(), false);
        async move { wire.receive_text(&text).await }
    });
    stream_barrier.wait_for_arrivals(1).await;
    let pings_before_the_open = ping_barrier_arrivals(&fixture, FakeSessionStage::Ping);
    ping_barrier.close();
    stream_barrier.open();
    // The stream's own readiness ping comes once the open has its identity.
    ping_barrier.wait_for_arrivals(pings_before_the_open + 1).await;

    let terminal = text_event(&wire.controls_overloaded().await.unwrap().expect("no terminal"));
    assert_eq!(terminal["type"], "stream.error");
    assert!(terminal["streamId"].is_string());
    assert_eq!(terminal["deviceId"], fixture.device_id());
    assert!(terminal["sessionId"].is_string());
    assert_eq!(terminal["generation"], 1);
    assert_eq!(terminal["reason"], "invalidated");
    assert_eq!(terminal["retryable"], false);
    assert_eq!(terminal["errorDetails"], json!([{"key": "field", "value": "control_rate"}]));
    assert_eq!(subscription.cancel_count(), 1);

    ping_barrier.open();
    assert!(opening.await.unwrap().unwrap().is_none());
    assert_eq!(subscription.cancel_count(), 1);
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    fixture.shut_down().await;
}

/// How many times the fake has passed `stage` so far.
fn ping_barrier_arrivals(fixture: &Fixture, stage: FakeSessionStage) -> usize {
    fixture.adapter.recorded_events().iter().filter(|event| event.stage == stage).count()
}

#[tokio::test]
async fn daemon_shutdown_supervises_a_bootstrap_that_ignores_cancellation() {
    let subscription = TestSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone());
    let stream_barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    stream_barrier.close();
    let wire = Arc::new(fixture.wire("shutdown-opening-stream"));
    let opening = tokio::spawn({
        let wire = wire.clone();
        let text = open_text(fixture.device_id(), false);
        async move { wire.receive_text(&text).await }
    });
    stream_barrier.wait_for_arrivals(1).await;
    let shutdown = fixture.application.begin_shutdown();
    assert!(!fixture.adapter.recorded_events().iter().any(|event| event.stage == FakeSessionStage::AdapterShutdown));

    stream_barrier.open();
    let terminal = text_event(&opening.await.unwrap().unwrap().expect("no terminal"));
    assert_eq!(terminal["type"], "stream.error");
    shutdown.await;
    assert_eq!(subscription.cancel_count(), 1);
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

#[tokio::test]
async fn an_invalid_first_message_a_client_binary_and_the_text_limit_fail_closed() {
    let fixture = fixture(TestSubscription::new(Vec::new()));

    let wrong_first = fixture.wire("wrong-first");
    let error = answer(&wrong_first, &control_text("ping", "wrong-first")).await;
    assert_eq!(error["type"], "stream.error");
    assert_eq!(error["errorCode"], "invalid_argument");
    assert_eq!(error["errorDetails"], json!([{"key": "field", "value": "first_message"}]));
    assert_eq!(error["correlationId"], "wrong-first");
    assert_eq!(wrong_first.close_disposition(), DaemonScreenStreamCloseDisposition::ProtocolError);

    let binary = fixture.wire("client-binary");
    let error = text_event(&binary.receive_binary().await.unwrap().unwrap());
    assert_eq!(error["errorCode"], "invalid_argument");
    assert_eq!(error["errorMessage"], "Binary client messages are not supported on a screen stream.");
    assert_eq!(binary.close_disposition(), DaemonScreenStreamCloseDisposition::ProtocolError);

    let mut options =
        DaemonScreenStreamWireSessionOptions::new(fixture.application.clone(), "limited", ProtocolVersion::CURRENT);
    options.maximum_message_bytes = 8;
    let limited = DaemonScreenStreamWireSession::new(options).unwrap();
    let error = answer(&limited, &"x".repeat(9)).await;
    assert_eq!(error["errorCode"], "invalid_argument");
    assert_eq!(error["errorDetails"], json!([{"key": "field", "value": "frame_size"}]));
    assert_eq!(limited.close_disposition(), DaemonScreenStreamCloseDisposition::MessageTooLarge);

    let unknown_field = fixture.wire("unknown-open-field");
    let error = answer(
        &unknown_field,
        &format!(
            r#"{{"type":"stream.open","requestId":"extra","deviceId":"{}","clientKind":"test","clientInstanceId":"tests","extra":true}}"#,
            fixture.device_id()
        ),
    )
    .await;
    assert_eq!(error["type"], "stream.error");
    assert_eq!(error["errorMessage"], "The WebSocket message did not match the screen stream protocol.");
    for identity in ["streamId", "deviceId", "sessionId", "generation"] {
        assert!(error.get(identity).is_none(), "{identity} on a pre-open error");
    }
    assert_eq!(unknown_field.close_disposition(), DaemonScreenStreamCloseDisposition::ProtocolError);

    let empty_request_id = fixture.wire("empty-request-id");
    let error = answer(
        &empty_request_id,
        &format!(
            r#"{{"type":"stream.open","requestId":"","deviceId":"{}","clientKind":"test","clientInstanceId":"tests"}}"#,
            fixture.device_id()
        ),
    )
    .await;
    assert_eq!(error["errorCode"], "invalid_argument");
    assert_eq!(error["errorDetails"], json!([{"key": "field", "value": "requestId"}]));
    assert_eq!(error["sequence"], 1);
    fixture.shut_down().await;
}

#[tokio::test]
async fn messages_are_read_as_the_daemons_other_clients_read_them() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let wire = fixture.wire("lenient-reading");
    // The first of two fields with one name counts, and an integer may be written as a number
    // that is exactly that integer.
    let opened = answer(
        &wire,
        &format!(
            r#"{{"type":"stream.open","type":"ping","requestId":"request-open","deviceId":"{}","clientKind":"test","clientInstanceId":"tests","watch":null}}"#,
            fixture.device_id()
        ),
    )
    .await;
    assert_eq!(opened["type"], "stream.opened");
    let pong = answer(&wire, r#"{"type":"ping","requestId":"ping-1","clientSentAtMonotonicNanoseconds":4.2e1}"#).await;
    assert_eq!(pong["type"], "stream.pong");
    assert_eq!(pong["clientSentAtMonotonicNanoseconds"], 42);
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_control_flood_is_a_non_retryable_policy_violation() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let wire = fixture.wire("control-flood");
    let terminal = text_event(&wire.controls_overloaded().await.unwrap().unwrap());
    assert_eq!(terminal["type"], "stream.error");
    assert_eq!(terminal["retryable"], false);
    assert_eq!(terminal["errorMessage"], "Too many screen stream controls are pending.");
    for identity in ["streamId", "deviceId", "sessionId", "generation"] {
        assert!(terminal.get(identity).is_none(), "{identity} on a pre-open error");
    }
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::PolicyViolation);
    assert!(wire.controls_overloaded().await.unwrap().is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn post_open_errors_keep_the_fenced_stream_and_session_identity() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let wire = fixture.wire("identified-error");
    let opened = answer(&wire, &open_text(fixture.device_id(), false)).await;

    let failed = answer(
        &wire,
        r#"{"type":"ping","requestId":"request-invalid","clientSentAtMonotonicNanoseconds":42,"extra":true}"#,
    )
    .await;
    assert_eq!(failed["type"], "stream.error");
    for identity in ["streamId", "deviceId", "sessionId", "generation"] {
        assert_eq!(failed[identity], opened[identity], "{identity}");
    }
    assert_eq!(failed["reason"], "invalidated");
    assert_eq!(failed["correlationId"], "request-open");
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::ProtocolError);
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_unknown_control_and_a_second_open_end_the_stream() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let unknown = fixture.wire("unknown-control");
    answer(&unknown, &open_text(fixture.device_id(), false)).await;
    let failed = answer(&unknown, &control_text("stream.rewind", "rewind")).await;
    assert_eq!(failed["errorDetails"], json!([{"key": "field", "value": "message_type"}]));
    assert_eq!(failed["correlationId"], "request-open");
    assert!(unknown.receive_text(&control_text("ping", "late")).await.unwrap().is_none());

    let reopened = fixture.wire("second-open");
    answer(&reopened, &open_text(fixture.device_id(), false)).await;
    let failed = answer(&reopened, &open_text(fixture.device_id(), false)).await;
    assert_eq!(failed["errorDetails"], json!([{"key": "field", "value": "message_type"}]));
    fixture.shut_down().await;
}

#[tokio::test]
async fn terminal_errors_carry_the_allowlisted_details() {
    let error =
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Android Emulator was not started by Trail.")
            .detail("reason", "emulator_control_token_unavailable")
            .detail("token", "never-leaves-the-daemon");
    let fixture = fixture(TestSubscription::with(
        Vec::new(),
        Some(ScreenStreamTerminal::producer_failure(error)),
        ScreenStreamCodec::H264,
    ));
    let wire = fixture.wire("details");
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap().unwrap();
    wire.mark_opened_event_enqueued();
    let terminal = consume_terminal(&wire).await;
    assert_eq!(terminal["errorCode"], "capability_unavailable");
    assert_eq!(terminal["errorDetails"], json!([{"key": "reason", "value": "emulator_control_token_unavailable"}]));
    fixture.shut_down().await;
}

#[tokio::test]
async fn producer_and_subscriber_terminals_keep_their_disposition_with_the_same_error_code() {
    let error = TrailError::new(TrailErrorCode::Timeout, "The test stream terminal timed out.").retryable(true);

    let producer = fixture(TestSubscription::with(
        Vec::new(),
        Some(ScreenStreamTerminal::producer_failure(error.clone())),
        ScreenStreamCodec::H264,
    ));
    let wire = producer.wire("producer-terminal");
    wire.receive_text(&open_text(producer.device_id(), false)).await.unwrap().unwrap();
    wire.mark_opened_event_enqueued();
    assert_eq!(consume_terminal(&wire).await["errorCode"], "timeout");
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::UnexpectedServerError);

    let subscriber = fixture(TestSubscription::with(
        Vec::new(),
        Some(ScreenStreamTerminal::subscriber_failure(error)),
        ScreenStreamCodec::H264,
    ));
    let wire = subscriber.wire("subscriber-terminal");
    wire.receive_text(&open_text(subscriber.device_id(), false)).await.unwrap().unwrap();
    wire.mark_opened_event_enqueued();
    assert_eq!(consume_terminal(&wire).await["errorCode"], "timeout");
    assert_eq!(wire.close_disposition(), DaemonScreenStreamCloseDisposition::PolicyViolation);
    assert_eq!(subscriber.adapter.active_session_count(), 1);

    producer.shut_down().await;
    subscriber.shut_down().await;
}

#[tokio::test]
async fn a_watch_only_stream_shows_the_holders_session_without_a_lease_and_refuses_input() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let holder = fixture.wire("holder-connection");
    let holder_opened = answer(&holder, &open_text(fixture.device_id(), false)).await;
    assert_eq!(holder_opened["type"], "stream.opened");

    let watcher = fixture.wire("watcher-connection");
    let opened = answer(&watcher, &open_text(fixture.device_id(), true)).await;
    assert_eq!(opened["type"], "stream.opened");
    assert_eq!(opened["sessionId"], holder_opened["sessionId"]);
    assert_eq!(opened["generation"], holder_opened["generation"]);

    // The watcher owns nothing on the Session: only the holder's lease is there.
    let session = fixture.only_session();
    assert_eq!(session.refcount, 1);
    let owners: Vec<_> = session.owners.iter().map(|owner| owner.client_instance_id.as_str()).collect();
    assert_eq!(owners, ["daemon-stream-tests"]);

    let rejected =
        answer(&watcher, &pointer_frame_text("watch-pointer", "watch-gesture", 1, &[(0, "began", 0.5)])).await;
    assert_eq!(rejected["type"], "stream.pointerRejected");
    assert_eq!(rejected["errorCode"], "input_unsupported");
    assert_eq!(rejected["errorDetails"], json!([{"key": "reason", "value": "watch_only"}]));

    let pong = answer(&watcher, &control_text("ping", "watch-ping")).await;
    assert_eq!(pong["type"], "stream.pong");

    let closed = answer(&watcher, &control_text("stream.close", "watch-close")).await;
    assert_eq!(closed["type"], "stream.closed");
    let after = fixture.only_session();
    assert_eq!(after.state, SessionLifecycleState::Ready);
    assert_eq!(after.refcount, 1);

    holder.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_watch_waiting_for_a_session_opens_none_and_ends_with_the_daemons_shutdown() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let watcher = Arc::new(fixture.wire("waiting-watcher"));
    let waiting = tokio::spawn({
        let watcher = watcher.clone();
        let text = open_text(fixture.device_id(), true);
        async move { watcher.receive_text(&text).await }
    });
    tokio::task::yield_now().await;

    fixture.shut_down().await;
    let event = text_event(&waiting.await.unwrap().unwrap().expect("no answer"));
    assert_eq!(event["type"], "stream.error");
    assert_eq!(fixture.adapter.create_count(), 0);
}

#[tokio::test]
async fn a_pointer_with_several_fingers_reaches_the_session_with_every_finger() {
    let received = Arc::new(Mutex::new(Vec::<InteractivePointerEvent>::new()));
    let setup = Setup { input: Some(recording_pointer(&received)), ..Setup::default() };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = fixture.wire("multi-finger-stream");
    wire.receive_text(&open_text(fixture.device_id(), false)).await.unwrap().unwrap();
    wire.mark_opened_event_enqueued();

    for (sequence, phase, x) in [(1, "began", 0.4), (2, "moved", 0.3), (3, "ended", 0.2)] {
        let text = pointer_frame_text(
            &format!("multi-{sequence}"),
            "gesture-multi",
            sequence,
            &[(0, phase, x), (1, phase, 1.0 - x)],
        );
        let accepted = answer(&wire, &text).await;
        assert_eq!(accepted["type"], "stream.pointerAccepted");
        assert_eq!(accepted["gestureId"], "gesture-multi");
        assert_eq!(accepted["gestureSequence"], sequence);
        assert_eq!(accepted["phase"], phase);
    }
    let events = lock(&received).clone();
    assert_eq!(events.iter().map(InteractivePointerEvent::finger_count).collect::<Vec<_>>(), [2, 2, 2]);
    assert_eq!(
        events.iter().map(InteractivePointerEvent::phase).collect::<Vec<_>>(),
        [InteractivePointerPhase::Began, InteractivePointerPhase::Moved, InteractivePointerPhase::Ended]
    );
    assert_eq!(events[1].points().iter().map(|point| point.x).collect::<Vec<_>>(), [0.3, 0.7]);

    // A contact id outside 0...9 is refused, not clamped.
    let rejected = answer(&wire, &pointer_frame_text("multi-bad", "gesture-bad", 1, &[(10, "began", 0.5)])).await;
    assert_eq!(rejected["type"], "stream.pointerRejected");
    assert_eq!(rejected["phase"], "began");
    // An id that is not even a byte gets the contract's own message.
    let rejected = answer(&wire, &pointer_frame_text("multi-huge", "gesture-huge", 1, &[(300, "began", 0.5)])).await;
    assert_eq!(rejected["errorMessage"], "A pointer contact ID must be 0 through 9.");
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[test]
fn a_touch_path_on_the_wire_keeps_at_most_start_middle_and_end() {
    assert_eq!(DaemonScreenStreamWireSession::wire_path(&[1]), [1]);
    assert_eq!(DaemonScreenStreamWireSession::wire_path(&[1, 2, 3]), [1, 2, 3]);
    assert_eq!(DaemonScreenStreamWireSession::wire_path(&(0..21).collect::<Vec<_>>()), [0, 10, 20]);
}

#[tokio::test]
async fn a_session_must_have_a_connection_a_limit_and_the_current_protocol() {
    let fixture = fixture(TestSubscription::new(Vec::new()));
    let empty = DaemonScreenStreamWireSessionOptions::new(fixture.application.clone(), "", ProtocolVersion::CURRENT);
    assert_eq!(
        DaemonScreenStreamWireSession::new(empty).err().map(|error| error.message),
        Some("The screen stream WebSocket connection ID must not be empty.".to_owned())
    );
    let mut zero =
        DaemonScreenStreamWireSessionOptions::new(fixture.application.clone(), "zero", ProtocolVersion::CURRENT);
    zero.maximum_message_bytes = 0;
    assert_eq!(
        DaemonScreenStreamWireSession::new(zero).err().map(|error| error.message),
        Some("The WebSocket message limit must be positive.".to_owned())
    );
    let older = ProtocolVersion { major: 0, minor: 2 };
    let other = DaemonScreenStreamWireSessionOptions::new(fixture.application.clone(), "other", older);
    assert_eq!(
        DaemonScreenStreamWireSession::new(other).err().map(|error| (error.code, error.message)),
        Some((TrailErrorCode::ProtocolMismatch, "Screen streaming speaks another Trail protocol.".to_owned()))
    );
}

/// Sends one frame and answers the type of the event it gets back.
async fn frame_type(
    wire: &DaemonScreenStreamWireSession,
    count: &mut usize,
    gesture_id: &str,
    sequence: u64,
    fingers: &[(i32, &str, f64)],
) -> String {
    *count += 1;
    let text = pointer_frame_text(&format!("finger-{count}"), gesture_id, sequence, fingers);
    answer(wire, &text).await["type"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn fingers_enter_and_leave_a_live_gesture_one_by_one_and_an_inconsistent_frame_is_refused() {
    use InteractivePointerPhase::{Cancelled, Ended, Moved};
    let received = Arc::new(Mutex::new(Vec::<InteractivePointerEvent>::new()));
    let setup = Setup {
        input: Some(recording_pointer(&received)),
        visual: Some(TestVisualSubscription::new(vec![visual_sample(0, 1)])),
        ..Setup::default()
    };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = fixture.wire("per-finger-stream");
    open_stream(&fixture, &wire).await;
    let mut count = 0;
    let accepted = "stream.pointerAccepted";
    let rejected = "stream.pointerRejected";

    // One finger down, a second enters in the middle, the first lifts and the second goes on.
    assert_eq!(frame_type(&wire, &mut count, "g1", 1, &[(0, "began", 0.2)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g1", 2, &[(0, "moved", 0.25), (1, "began", 0.7)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g1", 3, &[(0, "ended", 0.3), (1, "moved", 0.65)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g1", 4, &[(1, "moved", 0.6)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g1", 5, &[(1, "ended", 0.55)]).await, accepted);
    let events = lock(&received).clone();
    assert_eq!(events.iter().map(InteractivePointerEvent::finger_count).collect::<Vec<_>>(), [1, 2, 2, 1, 1]);
    assert_eq!(events[2].contacts.iter().map(|contact| contact.phase).collect::<Vec<_>>(), [Ended, Moved]);
    assert_eq!(events[3].contacts.iter().map(|contact| contact.id).collect::<Vec<_>>(), [1]);
    assert!(events[4].is_final());

    // A new gesture reuses the freed ids. A frame that repeats `began` for a finger already down
    // is refused and ends the gesture (its fingers are cancelled).
    assert_eq!(frame_type(&wire, &mut count, "g2", 1, &[(0, "began", 0.2), (1, "began", 0.8)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g2", 2, &[(0, "began", 0.2), (1, "moved", 0.8)]).await, rejected);
    let last = lock(&received).last().cloned().unwrap();
    assert_eq!(last.contacts.iter().map(|contact| contact.phase).collect::<Vec<_>>(), [Cancelled, Cancelled]);
    assert_eq!(last.sequence, 2);

    // `moved` for an id that is not down is refused.
    assert_eq!(frame_type(&wire, &mut count, "g3", 1, &[(0, "began", 0.2)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g3", 2, &[(0, "moved", 0.2), (4, "moved", 0.5)]).await, rejected);

    // A frame must list every finger still down.
    assert_eq!(frame_type(&wire, &mut count, "g4", 1, &[(0, "began", 0.2), (1, "began", 0.8)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g4", 2, &[(1, "moved", 0.8)]).await, rejected);

    // The sequence advances by exactly one.
    assert_eq!(frame_type(&wire, &mut count, "g5", 1, &[(0, "began", 0.2)]).await, accepted);
    assert_eq!(frame_type(&wire, &mut count, "g5", 3, &[(0, "ended", 0.2)]).await, rejected);

    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_pointer_gesture_and_atomic_commands_share_the_streams_session_lease() {
    use InteractivePointerPhase::{Began, Ended, Moved};
    let pointer_events = Arc::new(Mutex::new(Vec::<InteractivePointerEvent>::new()));
    let command_events = Arc::new(Mutex::new(Vec::<String>::new()));
    let visual = TestVisualSubscription::new(vec![visual_sample(0, 1), visual_sample(255, 2)]);
    let input = FakeInputFixture::with_operation({
        let command_events = command_events.clone();
        move |action| {
            lock(&command_events).push(command_name(action));
            Ok(action_result_at(0.25, 0.75))
        }
    })
    .with_interactive_pointer(record_into(&pointer_events));
    let setup = Setup { input: Some(input), visual: Some(visual.clone()), ..Setup::default() };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = fixture.wire("interactive-stream");
    open_stream(&fixture, &wire).await;

    let began = answer(&wire, &pointer_text("pointer-began", "gesture-1", 1, "began", 0.2, 0.3)).await;
    assert_eq!(began["type"], "stream.pointerAccepted");
    assert_eq!(began["gestureId"], "gesture-1");
    assert_eq!(began["gestureSequence"], 1);
    assert_eq!(began["phase"], "began");
    assert_eq!(claim_kinds(&fixture), [SessionClaimKind::InteractiveInput]);

    let moved = answer(&wire, &pointer_text("pointer-moved", "gesture-1", 2, "moved", 0.4, 0.5)).await;
    assert_eq!(moved["type"], "stream.pointerAccepted");
    assert_eq!(moved["gestureSequence"], 2);

    let ended = answer(&wire, &pointer_text("pointer-ended", "gesture-1", 3, "ended", 0.6, 0.7)).await;
    assert_eq!(ended["type"], "stream.pointerAccepted");
    assert_eq!(ended["phase"], "ended");
    assert!(claim_kinds(&fixture).is_empty());

    for (request_id, command, fields) in [
        ("command-type", "type", json!({"text": "hello"})),
        ("command-home", "home", json!({})),
        ("command-back", "back", json!({})),
        ("command-app-switcher", "appSwitcher", json!({})),
        ("command-shake", "shake", json!({})),
    ] {
        let accepted = answer(&wire, &command_text(request_id, command, fields)).await;
        assert_eq!(accepted["type"], "stream.commandAccepted", "{request_id}");
        assert_eq!(accepted["command"], command);
    }

    let pointer_events = lock(&pointer_events).clone();
    assert_eq!(pointer_events.iter().map(InteractivePointerEvent::phase).collect::<Vec<_>>(), [Began, Moved, Ended]);
    assert_eq!(pointer_events.iter().map(|event| event.sequence).collect::<Vec<_>>(), [1, 2, 3]);
    assert_eq!(*lock(&command_events), ["type:hello", "home", "back:true", "appSwitcher", "shake"]);
    assert_eq!(visual.cancel_count(), 1);
    let visual_stages =
        fixture.adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Visual).count();
    assert_eq!(visual_stages, 1);

    wire.disconnect().await;
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    assert!(session.claims.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn another_streams_pointer_arrives_as_stream_touch_and_its_sender_gets_none() {
    let input = FakeInputFixture::with_result(action_result_at(0.5, 0.5)).with_interactive_pointer(|_| Ok(()));
    let fixture = fixture_with(TestSubscription::new(Vec::new()), Setup { input: Some(input), ..Setup::default() });
    let device_id = fixture.device_id().to_owned();
    let open = |instance: &str| {
        json!({
            "type": "stream.open",
            "requestId": format!("open-{instance}"),
            "deviceId": device_id,
            "clientKind": "test",
            "clientInstanceId": instance,
        })
        .to_string()
    };
    let watcher = fixture.wire("touch-watcher");
    let mut options = DaemonScreenStreamWireSessionOptions::new(
        fixture.application.clone(),
        "touch-sender",
        ProtocolVersion::CURRENT,
    );
    options.client_name = Some("Trail · Ada".to_owned());
    let sender = DaemonScreenStreamWireSession::new(options).unwrap();
    for (wire, instance) in [(&watcher, "watcher"), (&sender, "sender")] {
        wire.receive_text(&open(instance)).await.unwrap().expect("no stream.opened");
        wire.mark_opened_event_enqueued();
    }
    let mut watching = watcher.touches().await.expect("the watcher has no touches");
    let mut sending = sender.touches().await.expect("the sender has no touches");

    sender.receive_text(&pointer_text("pointer-began", "gesture-touch", 1, "began", 0.2, 0.3)).await.unwrap().unwrap();
    sender.receive_text(&pointer_text("pointer-ended", "gesture-touch", 2, "ended", 0.2, 0.3)).await.unwrap().unwrap();

    let mut events = Vec::new();
    for _ in 0..2 {
        let touch = tokio::time::timeout(Duration::from_secs(10), watching.next())
            .await
            .expect("no touch")
            .expect("the touches ended");
        let message = watcher.touch_message(&touch).unwrap().expect("no stream.touch");
        assert!(matches!(message, DaemonScreenStreamOutbound::Text { terminal: false, .. }));
        events.push(text_event(&message));
    }
    assert_eq!(events.iter().map(|event| event["type"].clone()).collect::<Vec<_>>(), ["stream.touch", "stream.touch"]);
    assert_eq!(events.iter().map(|event| event["kind"].clone()).collect::<Vec<_>>(), ["pointer", "pointer"]);
    // One frame a stream.touch, every finger a contact with its own phase; no path, no phase.
    let phases: Vec<Vec<Value>> = events
        .iter()
        .map(|event| event["contacts"].as_array().unwrap().iter().map(|contact| contact["phase"].clone()).collect())
        .collect();
    assert_eq!(phases, [vec![json!("began")], vec![json!("ended")]]);
    for event in &events {
        assert!(event.get("phase").is_none(), "{event}");
        assert_eq!(event["points"], json!([]));
        assert_eq!(event["touchId"], "gesture-touch");
        assert!(event.get("durationMs").is_none(), "{event}");
        assert_eq!(event["deviceId"], device_id.as_str());
    }
    // The sender's client, with the name its upgrade carried.
    let author = &events[0]["author"];
    assert_eq!(author["kind"], "test");
    assert_eq!(author["instanceId"], "sender");
    assert_eq!(author["name"], "Trail · Ada");
    let contact = &events[0]["contacts"][0];
    assert_eq!(contact["id"], 0);
    assert_eq!(contact["point"]["x"], 0.2);
    assert_eq!(contact["point"]["y"], 0.3);

    sender.disconnect().await;
    watcher.disconnect().await;
    // Closing the streams ends their touches: the writer waiting on them returns.
    let mut sent = Vec::new();
    while let Some(touch) =
        tokio::time::timeout(Duration::from_secs(10), sending.next()).await.expect("the sender's touches did not end")
    {
        sent.push(touch);
    }
    assert!(sent.is_empty());
    let after = tokio::time::timeout(Duration::from_secs(10), watching.next()).await;
    assert!(after.expect("the watcher's touches did not end").is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_new_gesture_supersedes_one_its_client_abandoned_instead_of_holding_the_claim() {
    use InteractivePointerPhase::{Began, Cancelled};
    let received = Arc::new(Mutex::new(Vec::<InteractivePointerEvent>::new()));
    let input =
        FakeInputFixture::with_result(action_result_at(0.5, 0.5)).with_interactive_pointer(record_into(&received));
    let fixture = fixture_with(TestSubscription::new(Vec::new()), Setup { input: Some(input), ..Setup::default() });
    let wire = fixture.wire("abandoned-gesture-stream");
    open_stream(&fixture, &wire).await;

    for (request_id, gesture_id) in [("began-1", "gesture-1"), ("began-2", "gesture-2")] {
        let began = answer(&wire, &pointer_text(request_id, gesture_id, 1, "began", 0.2, 0.3)).await;
        assert_eq!(began["type"], "stream.pointerAccepted");
        assert_eq!(began["gestureId"], gesture_id);
    }
    assert_eq!(claim_kinds(&fixture), [SessionClaimKind::InteractiveInput]);
    let events = lock(&received).clone();
    assert_eq!(
        events.iter().map(|event| event.gesture_id.as_str()).collect::<Vec<_>>(),
        ["gesture-1", "gesture-1", "gesture-2"]
    );
    assert_eq!(events.iter().map(InteractivePointerEvent::phase).collect::<Vec<_>>(), [Began, Cancelled, Began]);

    // A refused out-of-order phase ends the held gesture: the client has dropped it.
    let stale = answer(&wire, &pointer_text("moved-stale", "gesture-2", 5, "moved", 0.4, 0.5)).await;
    assert_ne!(stale["type"], "stream.pointerAccepted");
    assert!(claim_kinds(&fixture).is_empty());

    // A command between gestures ends one whose end never arrived.
    wire.receive_text(&pointer_text("began-3", "gesture-3", 1, "began", 0.2, 0.3)).await.unwrap().unwrap();
    let home = answer(&wire, &command_text("command-home", "home", json!({}))).await;
    assert_eq!(home["type"], "stream.commandAccepted");
    assert!(claim_kinds(&fixture).is_empty());
    let events = lock(&received).clone();
    assert_eq!(
        events[events.len() - 2..].iter().map(InteractivePointerEvent::phase).collect::<Vec<_>>(),
        [Began, Cancelled]
    );

    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn hinge_and_orientation_commands_drive_the_sessions_fold_and_invalid_ones_are_rejected() {
    let fold = Arc::new(FakeFoldFixture::new(
        DeviceFoldState::new(DevicePosture::Unfolded, Some(180.0), 3, 2, None, DevicePose::ALL).unwrap(),
        |_, current| Ok(current.clone()),
    ));
    let input = FakeInputFixture::with_result(action_result_at(0.5, 0.5)).with_interactive_pointer(|_| Ok(()));
    let setup = Setup { input: Some(input), fold: Some(fold.clone()), ..Setup::default() };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = fixture.wire("fold-drive-stream");
    open_stream(&fixture, &wire).await;

    let hinge = answer(&wire, &command_text("drive-hinge", "hinge", json!({"degrees": 135}))).await;
    assert_eq!(hinge["type"], "stream.commandAccepted");
    assert_eq!(hinge["command"], "hinge");
    let turn =
        answer(&wire, &command_text("drive-orientation", "orientation", json!({"orientation": "landscapeLeft"}))).await;
    assert_eq!(turn["type"], "stream.commandAccepted");
    assert_eq!(fold.drives(), [DeviceFoldDrive::Hinge { degrees: 135.0 }]);
    assert_eq!(fold.turns(), [DevicePhysicalOrientation::LandscapeLeft]);

    // A hinge without an angle, an angle on another command, or a value out of range never
    // reaches the device.
    for (request_id, command, fields) in [
        ("missing-degrees", "hinge", json!({})),
        ("degrees-on-home", "home", json!({"degrees": 90})),
        ("out-of-range", "hinge", json!({"degrees": 200})),
        ("face-up", "orientation", json!({"orientation": "faceUp"})),
    ] {
        let outbound = wire.receive_text(&command_text(request_id, command, fields)).await.unwrap().expect("no answer");
        let event = text_event(&outbound);
        assert_ne!(event["type"], "stream.commandAccepted", "{request_id} must be rejected");
        if !outbound.is_terminal() && event["type"] == "stream.commandRejected" {
            assert_eq!(event["errorCode"], "invalid_argument", "{request_id}");
        }
        if outbound.is_terminal() {
            break;
        }
    }
    assert_eq!(fold.drives().len(), 1);
    assert_eq!(fold.turns().len(), 1);
    wire.disconnect().await;
    fixture.shut_down().await;
}

// Android's Back is the system key: it is dispatched at once, never held behind a visual baseline
// (a host screenshot per sample on Android) nor failed on a change the sampling missed.
#[tokio::test]
async fn android_back_dispatches_the_system_back_key_without_a_visual_wait() {
    let command_events = Arc::new(Mutex::new(Vec::<String>::new()));
    let visual = TestVisualSubscription::new(vec![visual_sample(0, 1), visual_sample(255, 2)]);
    let input = FakeInputFixture::with_operation({
        let command_events = command_events.clone();
        move |action| {
            let name = command_name(action);
            lock(&command_events).push(if name.starts_with("back:") { name } else { "unexpected".to_owned() });
            Ok(bare_action_result())
        }
    });
    let setup = Setup { input: Some(input), visual: Some(visual.clone()), android: true, ..Setup::default() };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = fixture.wire("android-back-stream");
    open_stream(&fixture, &wire).await;

    let accepted = answer(&wire, &command_text("android-command-back", "back", json!({}))).await;
    assert_eq!(accepted["type"], "stream.commandAccepted");
    assert_eq!(accepted["command"], "back");
    assert_eq!(*lock(&command_events), ["back:false"]);
    assert_eq!(visual.cancel_count(), 0);

    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn ios_back_is_rejected_when_the_best_effort_gesture_changes_nothing_on_screen() {
    let command_events = Arc::new(Mutex::new(Vec::<String>::new()));
    let visual = TestVisualSubscription::new(vec![visual_sample(0, 1), visual_sample(0, 2)]);
    let input = FakeInputFixture::with_operation({
        let command_events = command_events.clone();
        move |action| {
            let name = command_name(action);
            if name.starts_with("back:") {
                lock(&command_events).push(name);
            }
            Ok(bare_action_result())
        }
    });
    let setup = Setup { input: Some(input), visual: Some(visual.clone()), ..Setup::default() };
    let fixture = fixture_with(TestSubscription::new(Vec::new()), setup);
    let wire = Arc::new(fixture.wire("ios-back-stream"));
    open_stream(&fixture, &wire).await;

    let input_barrier = fixture.adapter.barrier(FakeSessionStage::Input);
    let response = tokio::spawn({
        let wire = wire.clone();
        async move { wire.receive_text(&command_text("ios-command-back-no-change", "back", json!({}))).await }
    });
    input_barrier.wait_for_arrivals(1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    fixture.clock.advance_by(10_000_000_000);
    let rejected = text_event(&response.await.unwrap().unwrap().expect("no answer"));

    assert_eq!(rejected["type"], "stream.commandRejected");
    assert_eq!(rejected["command"], "back");
    assert_eq!(rejected["errorCode"], "timeout");
    assert_eq!(*lock(&command_events), ["back:true"]);
    assert_eq!(visual.cancel_count(), 1);

    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn statistics_keep_the_upstream_cadence_and_carry_only_the_current_transport_snapshot() {
    let histogram = ScreenStreamDurationHistogram::new(1, 5, 5, &[1; 15]).unwrap();
    let statistics = ScreenStreamStatistics {
        sampled_at_monotonic_nanoseconds: 321,
        epoch: ScreenStreamEpoch::new(3).unwrap(),
        producer: ScreenStreamProducerStatistics {
            captured_frame_count: 11,
            coalesced_frame_count: 2,
            producer_dropped_frame_count: 1,
            encoded_frame_count: 8,
            keyframe_count: 3,
            encoded_byte_count: 4_096,
            stable_pixel_copy_count: 8,
            stable_pixel_copied_byte_count: 8_192,
            encoded_payload_materialization_count: 8,
            encoded_payload_materialized_byte_count: 4_096,
            active_source_count: 1,
            active_encoder_count: 1,
            active_subscriber_count: 1,
            registered_framebuffer_callback_count: 1,
            encode_in_flight_count: 0,
            pending_frame_count: 0,
            capture_to_encode_start_nanoseconds: histogram,
            encode_nanoseconds: histogram,
        },
        subscriber: ScreenStreamSubscriberStatistics {
            dropped_frame_count: 4,
            resynchronization_count: 2,
            buffered_chunk_count: 1,
            buffered_byte_count: 200,
            awaiting_keyframe_count: 0,
            queue_nanoseconds: histogram,
            first_synchronization_point_nanoseconds: histogram,
        },
        transport: ScreenStreamTransportStatistics::ZERO,
    };
    let fixture = fixture(TestSubscription::new(vec![ScreenStreamEvent::Statistics(Box::new(statistics))]));
    let mut options = DaemonScreenStreamWireSessionOptions::new(
        fixture.application.clone(),
        "nested-statistics",
        ProtocolVersion::CURRENT,
    );
    let snapshot = |total: u64| DaemonScreenStreamDurationHistogramSnapshot {
        sample_count: 1,
        total_nanoseconds: total,
        maximum_nanoseconds: total,
        cumulative_bucket_counts: vec![1; 15],
    };
    options.transport_statistics = Arc::new(move || DaemonScreenStreamTransportStatisticsSnapshot {
        written_media_count: 7,
        written_media_byte_count: 8_000,
        buffered_element_count: 1,
        buffered_byte_count: 250,
        write_in_flight_count: 1,
        pending_send_count: 0,
        active_stream_task_count: 4,
        queue_nanoseconds: snapshot(9),
        write_nanoseconds: snapshot(10),
    });
    let wire = DaemonScreenStreamWireSession::new(options).unwrap();
    open_stream(&fixture, &wire).await;

    let outbound = wire.next_media().await.unwrap().expect("no statistics");
    let DaemonScreenStreamOutbound::Text { text, terminal: false } = &outbound else {
        panic!("expected the statistics event as text, got {outbound:?}");
    };
    // The event is the contract's own.
    let event: trail_api::ScreenStreamStatisticsEvent = serde_json::from_str(text).unwrap();
    assert_eq!(event.statistics.sampled_at_monotonic_nanoseconds, 321);
    assert_eq!(event.statistics.epoch, 3);
    assert_eq!(event.statistics.producer.captured_frame_count, 11);
    assert_eq!(event.statistics.subscriber.dropped_frame_count, 4);
    assert_eq!(event.statistics.transport.written_media_count, 7);
    assert_eq!(event.statistics.transport.buffered_element_count, 1);
    assert_eq!(event.statistics.transport.active_stream_task_count, 4);
    assert_eq!(event.statistics.transport.wire_payload_materialization_count, 0);
    assert_eq!(event.statistics.transport.queue_nanoseconds.cumulative_bucket_counts.len(), 15);

    wire.disconnect().await;
    fixture.shut_down().await;
}
