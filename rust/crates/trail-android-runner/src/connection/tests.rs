//! The connection against an in-process Runner that speaks the protocol.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::sync::{Semaphore, watch};
use tokio::task::JoinHandle;
use trail_base::{DeviceId, DeviceNamespace, testing::FakeRuntimeClock};
use trail_runtime::{
    ElementTarget, ElementTargetSelectors, GenerationToken, InputDuration, InputResolutionMethod,
    InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PhysicalInputAction,
    PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest, ScreenPixelSize,
    SessionComponentFailure,
};

use super::*;
use crate::protocol::*;
use crate::socket::AndroidRunnerSocket;
use crate::test_support::{Peer, RecordingForward, ScriptedSocket, lock, transport};

const INSTANCE: &str = "runner-instance-1";
const CHALLENGE: &str = "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY=";
const APPLICATION: &str = "com.example.app";
const SECOND: u64 = 1_000_000_000;

#[derive(Clone, Copy, PartialEq)]
enum ActionAnswer {
    Success,
    Error(&'static str, &'static str),
    /// Held until `action_release` gets a permit.
    Blocked,
    Silent,
}

#[derive(Clone, Copy, Default, Debug)]
struct Counts {
    ping: usize,
    shutdown: usize,
    screen: usize,
    perception: usize,
    tree: usize,
    hit_test: usize,
    clipboard_support: usize,
    clipboard_read: usize,
    clipboard_write: usize,
    action: usize,
    pointer: usize,
}

struct Runner {
    instance: String,
    maximum_ping_responses: usize,
    block_screen: bool,
    action: ActionAnswer,
    counts: watch::Sender<Counts>,
    accepted_proof: Mutex<Option<String>>,
    screen_release: Semaphore,
    action_release: Semaphore,
    active_output: AtomicUsize,
    maximum_concurrent_output: AtomicUsize,
}

impl Runner {
    fn counts(&self) -> Counts {
        *self.counts.borrow()
    }

    async fn wait_until(&self, reached: impl Fn(&Counts) -> bool) {
        let mut counts = self.counts.subscribe();
        counts.wait_for(|counts| reached(counts)).await.expect("the runner outlives the test");
    }

    fn count(&self, change: impl FnOnce(&mut Counts)) {
        self.counts.send_modify(change);
    }

    fn output_started(&self) {
        let active = self.active_output.fetch_add(1, Ordering::SeqCst) + 1;
        self.maximum_concurrent_output.fetch_max(active, Ordering::SeqCst);
    }

    fn output_ended(&self) {
        self.active_output.fetch_sub(1, Ordering::SeqCst);
    }
}

fn decode<P: DeserializeOwned>(body: &[u8]) -> P {
    serde_json::from_slice::<AndroidRunnerEnvelope<P>>(body).expect("request").payload
}

fn framed<P: Serialize>(kind: &str, request_id: Option<&str>, payload: P) -> Vec<u8> {
    let maximum = Protocol::MAXIMUM_TOOL_FRAME_SIZE;
    let body = Protocol::encode(
        &AndroidRunnerEnvelope {
            version: Protocol::VERSION,
            kind: kind.to_owned(),
            request_id: request_id.map(str::to_owned),
            payload,
        },
        maximum,
    )
    .expect("encodable");
    Protocol::frame(&body, maximum).expect("frame")
}

#[derive(serde::Deserialize)]
struct Probe {
    #[serde(rename = "type")]
    kind: String,
    #[serde(rename = "requestID")]
    request_id: Option<String>,
}

#[async_trait]
impl Peer for Runner {
    async fn respond(&self, frame: &[u8]) -> Vec<Vec<u8>> {
        let body = &frame[4..];
        let probe: Probe = serde_json::from_slice(body).expect("envelope");
        let kind = probe.kind.as_str();
        if kind == message_type::ACCEPTED {
            *lock(&self.accepted_proof) = Some(decode::<AndroidRunnerAcceptedPayload>(body).proof);
            return Vec::new();
        }
        let id = probe.request_id.expect("request id");
        let id = Some(id.as_str());
        let instance = self.instance.clone();
        let response = match kind {
            message_type::PING => {
                self.count(|counts| counts.ping += 1);
                if self.counts().ping > self.maximum_ping_responses {
                    return Vec::new();
                }
                framed(message_type::PONG, id, AndroidRunnerInstancePayload { runner_instance_id: instance })
            }
            message_type::SHUTDOWN => {
                self.count(|counts| counts.shutdown += 1);
                framed(message_type::CLOSING, id, AndroidRunnerInstancePayload { runner_instance_id: instance })
            }
            message_type::SCREEN_GET => {
                self.output_started();
                self.count(|counts| counts.screen += 1);
                if self.block_screen {
                    self.screen_release.acquire().await.expect("open").forget();
                }
                self.output_ended();
                let payload = AndroidRunnerScreenPayload { runner_instance_id: instance, geometry: geometry() };
                framed(message_type::SCREEN, id, payload)
            }
            message_type::PERCEPTION_SNAPSHOT => {
                self.output_started();
                self.count(|counts| counts.perception += 1);
                self.output_ended();
                framed(message_type::PERCEPTION_SNAPSHOT_RESULT, id, perception(instance))
            }
            message_type::ACCESSIBILITY_TREE => {
                self.count(|counts| counts.tree += 1);
                let payload = AndroidRunnerAccessibilityTreePayload {
                    runner_instance_id: instance,
                    geometry: geometry(),
                    nodes: accessibility_nodes(),
                    application_id: None,
                    truncation_reason: None,
                };
                framed(message_type::ACCESSIBILITY_TREE_RESULT, id, payload)
            }
            message_type::ACCESSIBILITY_HIT_TEST => {
                self.count(|counts| counts.hit_test += 1);
                let payload = AndroidRunnerAccessibilityHitTestPayload {
                    runner_instance_id: instance,
                    geometry: geometry(),
                    node: accessibility_nodes().pop(),
                };
                framed(message_type::ACCESSIBILITY_HIT_TEST_RESULT, id, payload)
            }
            message_type::CLIPBOARD_SUPPORT => {
                self.count(|counts| counts.clipboard_support += 1);
                let payload =
                    AndroidRunnerClipboardSupportPayload { runner_instance_id: instance, read: true, write: true };
                framed(message_type::CLIPBOARD_SUPPORT_RESULT, id, payload)
            }
            message_type::CLIPBOARD_READ => {
                self.count(|counts| counts.clipboard_read += 1);
                let payload = AndroidRunnerClipboardReadPayload {
                    runner_instance_id: instance,
                    text_base64: STANDARD.encode("Runner clipboard 👋"),
                };
                framed(message_type::CLIPBOARD_READ_RESULT, id, payload)
            }
            message_type::CLIPBOARD_WRITE => {
                self.count(|counts| counts.clipboard_write += 1);
                let text = decode::<AndroidRunnerClipboardWritePayload>(body).text_base64;
                let count = STANDARD.decode(text).expect("base64").len();
                let payload = AndroidRunnerClipboardWriteResultPayload {
                    runner_instance_id: instance,
                    byte_count: i64::try_from(count).expect("fits"),
                };
                framed(message_type::CLIPBOARD_WRITE_RESULT, id, payload)
            }
            message_type::ACTION_PERFORM => {
                self.count(|counts| counts.action += 1);
                let request = decode::<AndroidRunnerActionRequestPayload>(body);
                match self.action {
                    ActionAnswer::Silent => return Vec::new(),
                    ActionAnswer::Error(code, message) => {
                        let payload = AndroidRunnerErrorPayload {
                            runner_instance_id: instance,
                            code: code.into(),
                            message: message.into(),
                            retryable: None,
                        };
                        framed(message_type::ERROR, id, payload)
                    }
                    ActionAnswer::Blocked => {
                        self.action_release.acquire().await.expect("open").forget();
                        framed(message_type::ACTION_PERFORMED, id, performed(instance, request))
                    }
                    ActionAnswer::Success => framed(message_type::ACTION_PERFORMED, id, performed(instance, request)),
                }
            }
            message_type::POINTER_PERFORM => {
                self.count(|counts| counts.pointer += 1);
                let request = decode::<AndroidRunnerPointerRequestPayload>(body);
                let payload = AndroidRunnerPointerPerformedPayload {
                    runner_instance_id: instance,
                    gesture_id: request.gesture_id,
                    sequence: request.sequence,
                    phase: request.phase,
                };
                framed(message_type::POINTER_PERFORMED, id, payload)
            }
            other => panic!("unexpected message {other}"),
        };
        vec![response]
    }
}

fn performed(instance: String, request: AndroidRunnerActionRequestPayload) -> AndroidRunnerActionPerformedPayload {
    let resolution = if let Some(target) = request.target {
        Some(AndroidRunnerActionResolutionPayload {
            method: "nativeElement".into(),
            target: Some(target),
            point: None,
            end_point: None,
            frame_in_screen_points: Some(rect(10.0, 20.0, 80.0, 44.0)),
            geometry: None,
        })
    } else {
        let method = serde_json::to_value(InputResolutionMethod::ExplicitPoint).expect("method");
        request.point.map(|point| AndroidRunnerActionResolutionPayload {
            method: method.as_str().expect("string").into(),
            target: None,
            point: Some(point),
            end_point: request.end_point,
            frame_in_screen_points: None,
            geometry: Some(geometry()),
        })
    };
    AndroidRunnerActionPerformedPayload {
        runner_instance_id: instance,
        action_id: request.action_id,
        scope: request.scope,
        kind: request.kind,
        resolution,
        resolution_nanoseconds: 0,
        dispatch_nanoseconds: 42,
        touches: None,
    }
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> AndroidRunnerScreenRectPayload {
    AndroidRunnerScreenRectPayload { x, y, width, height }
}

fn geometry() -> AndroidRunnerScreenGeometryPayload {
    AndroidRunnerScreenGeometryPayload {
        viewport_in_screen_points: rect(0.0, 0.0, 100.0, 200.0),
        pixel_size: Some(AndroidRunnerScreenPixelSizePayload { width: 200, height: 400 }),
        scale: 2.0,
        orientation: "portrait".into(),
        device_physical_orientation: Some("portrait".into()),
        surface_rotation: None,
        corner_radii: None,
    }
}

fn perception(instance: String) -> AndroidRunnerPerceptionSnapshotPayload {
    let node = |index: i64, role: &str, identifier: &str, label: &str, frame| AndroidRunnerPerceptionNodePayload {
        index,
        parent_index: (index > 0).then_some(0),
        role: role.into(),
        platform_role: role.into(),
        accessibility_identifier: Some(identifier.into()),
        label: Some(label.into()),
        title: None,
        value: None,
        placeholder: None,
        frame_in_screen_points: frame,
        enabled: true,
        focused: None,
        selected: None,
        heading: None,
        checkable: None,
        checked: None,
        system_owner: None,
        scrollable: None,
        can_scroll_forward: None,
        can_scroll_backward: None,
    };
    AndroidRunnerPerceptionSnapshotPayload {
        runner_instance_id: instance,
        application_id: APPLICATION.into(),
        geometry: geometry(),
        nodes: vec![
            node(0, "application", "output-root", "Output", rect(0.0, 0.0, 100.0, 200.0)),
            node(1, "button", "continue", "Continue", rect(10.0, 20.0, 80.0, 44.0)),
        ],
        truncated: false,
        truncation_reason: None,
        keyboard_visible: false,
    }
}

fn accessibility_nodes() -> Vec<AndroidRunnerAccessibilityNodePayload> {
    let node = |index: i64, role: &str, label: &str, frame| AndroidRunnerAccessibilityNodePayload {
        index,
        parent_index: (index > 0).then_some(0),
        depth: index,
        role: Some(role.into()),
        subrole: None,
        label: Some(label.into()),
        identifier: None,
        value: None,
        help: None,
        placeholder: None,
        role_description: None,
        frame_in_screen_points: Some(frame),
        enabled: Some(true),
        focused: Some(false),
        selected: Some(false),
        traits_raw: Some(0),
        secure: false,
        heading: None,
        checkable: None,
        checked: None,
        class_name: None,
        package_name: None,
    };
    vec![
        node(0, "window", "Output", rect(0.0, 0.0, 100.0, 200.0)),
        node(1, "button", "Continue", rect(10.0, 20.0, 80.0, 44.0)),
    ]
}

struct Options {
    host_secret: u8,
    runner_instance: &'static str,
    maximum_ping_responses: usize,
    block_screen: bool,
    action: ActionAnswer,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            host_secret: 0x11,
            runner_instance: INSTANCE,
            maximum_ping_responses: usize::MAX,
            block_screen: false,
            action: ActionAnswer::Success,
        }
    }
}

struct Fixture {
    expectation: AndroidRunnerHandshakeExpectation,
    secret: Vec<u8>,
    runner: Arc<Runner>,
    socket: Arc<ScriptedSocket>,
    forward: Arc<RecordingForward>,
    clock: Arc<FakeRuntimeClock>,
}

impl Fixture {
    fn new(options: Options) -> Self {
        let generation = GenerationToken {
            daemon_boot_id: "daemon-boot-1".into(),
            device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").expect("device id"),
            boot_identity: "12345678-1234-4234-8234-123456789abc".into(),
            ordinal: 1,
            session_id: "session-1".into(),
        };
        let expectation =
            AndroidRunnerHandshakeExpectation::new("runner-build-1", "artifact-1", generation.clone(), "nonce-1")
                .expect("expectation");
        let claims = AndroidRunnerHandshakeClaims {
            product: AndroidRunnerHandshakeExpectation::PRODUCT.into(),
            platform: AndroidRunnerHandshakeExpectation::PLATFORM.into(),
            protocol_version: Protocol::VERSION,
            build_identity: "runner-build-1".into(),
            artifact_generation: "artifact-1".into(),
            daemon_boot_id: generation.daemon_boot_id.clone(),
            device_id: generation.device_id.as_str().into(),
            boot_identity: generation.boot_identity.clone(),
            session_id: generation.session_id.clone(),
            generation_ordinal: generation.ordinal,
            runner_instance_id: INSTANCE.into(),
            nonce: "nonce-1".into(),
            runner_challenge: CHALLENGE.into(),
        };
        // The Runner signs with 0x11; `host_secret` is what the host holds.
        let authentication = Protocol::authentication(&claims, &[0x11; 32]).expect("signed");
        let handshake = framed(message_type::HANDSHAKE, None, AndroidRunnerHandshakePayload { claims, authentication });
        let runner = Arc::new(Runner {
            instance: options.runner_instance.into(),
            maximum_ping_responses: options.maximum_ping_responses,
            block_screen: options.block_screen,
            action: options.action,
            counts: watch::Sender::default(),
            accepted_proof: Mutex::default(),
            screen_release: Semaphore::new(0),
            action_release: Semaphore::new(0),
            active_output: AtomicUsize::new(0),
            maximum_concurrent_output: AtomicUsize::new(0),
        });
        Self {
            expectation,
            secret: vec![options.host_secret; 32],
            socket: ScriptedSocket::new(vec![handshake], Some(runner.clone())),
            runner,
            forward: Arc::default(),
            clock: Arc::new(FakeRuntimeClock::new(0)),
        }
    }

    async fn open(&self) -> Result<Arc<AndroidRunnerConnection>, SessionSetupFailure> {
        let options = AndroidRunnerConnectionOptions { clock: self.clock.clone(), ..Default::default() };
        let transport = transport(self.socket.clone(), self.forward.clone());
        AndroidRunnerConnection::open(transport, &self.expectation, &self.secret, options).await.map(Arc::new)
    }

    fn closes(&self) -> (usize, usize) {
        (self.socket.close_count(), self.forward.close_count())
    }

    async fn socket_closed(&self) {
        while self.forward.close_count() == 0 {
            tokio::task::yield_now().await;
        }
    }
}

async fn connected(options: Options) -> (Fixture, Arc<AndroidRunnerConnection>) {
    let fixture = Fixture::new(options);
    let connection = fixture.open().await.expect("opened");
    (fixture, connection)
}

/// Runs `call` on the connection in its own task.
fn spawn<T, F>(
    connection: &Arc<AndroidRunnerConnection>,
    call: impl FnOnce(Arc<AndroidRunnerConnection>) -> F,
) -> JoinHandle<T>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    tokio::spawn(call(connection.clone()))
}

fn screen(connection: &Arc<AndroidRunnerConnection>) -> JoinHandle<TrailResult<ScreenGeometry>> {
    spawn(connection, |connection| async move { connection.screen_geometry().await })
}

fn perceive(connection: &Arc<AndroidRunnerConnection>) -> JoinHandle<TrailResult<PlatformPerceptionObservation>> {
    spawn(connection, |connection| async move { connection.capture_perception(request()).await })
}

fn perform(
    connection: &Arc<AndroidRunnerConnection>,
    action: PlatformInputActionRequest,
) -> JoinHandle<TrailResult<trail_runtime::PlatformActionResult>> {
    spawn(connection, |connection| async move { connection.perform_input(action).await })
}

fn ping(connection: &Arc<AndroidRunnerConnection>) -> JoinHandle<TrailResult<()>> {
    spawn(connection, |connection| async move { connection.ping().await })
}

async fn settle() {
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
}

fn request() -> PerceptionRequest {
    PerceptionRequest::new(APPLICATION).expect("request")
}

fn input(id: char, action: PlatformInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: format!("{id}aaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"),
        action,
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

fn physical(id: char, action: PhysicalInputAction) -> PlatformInputActionRequest {
    input(id, PlatformInputAction::Physical(action))
}

fn home() -> PlatformInputActionRequest {
    physical('a', PhysicalInputAction::Home)
}

fn long_press(milliseconds: u64) -> PlatformInputActionRequest {
    let point = NormalizedPoint::new(0.5, 0.5).expect("point");
    let duration = InputDuration::new(milliseconds).expect("duration");
    physical('d', PhysicalInputAction::LongPress { point, duration })
}

fn element_tap(selectors: ElementTargetSelectors) -> PlatformInputActionRequest {
    let target = ElementTarget::new(selectors).expect("target");
    let application_id = APPLICATION.to_owned();
    input('b', PlatformInputAction::Element(PlatformElementInputAction::Tap { application_id, target }))
}

fn missing_element_tap() -> PlatformInputActionRequest {
    element_tap(ElementTargetSelectors { accessibility_identifier: Some("missing".into()), ..Default::default() })
}

#[tokio::test]
async fn open_authenticates_pings_and_shuts_down_once() {
    let (fixture, connection) = connected(Options::default()).await;
    assert_eq!(fixture.runner.counts().ping, 1);
    // The host proves it holds the secret before the Runner serves it.
    let proof = Protocol::accepted_proof(CHALLENGE, INSTANCE, "nonce-1", &fixture.secret).expect("proof");
    assert_eq!(lock(&fixture.runner.accepted_proof).clone(), Some(proof));

    let (first, second) = tokio::join!(connection.shutdown(), connection.shutdown());
    for report in [first, second] {
        assert!(report.resource_absence_proven && report.failures.is_empty());
    }
    assert_eq!(fixture.runner.counts().shutdown, 1);
    assert_eq!(fixture.closes(), (1, 1));
}

async fn refused(options: Options) -> TrailErrorCode {
    let fixture = Fixture::new(options);
    let failure = fixture.open().await.err().expect("refused");
    assert!(failure.resource_absence_proven);
    assert_eq!(fixture.closes(), (1, 1));
    failure.error.code
}

#[tokio::test]
async fn a_bad_handshake_secret_fails_closed() {
    let code = refused(Options { host_secret: 0x22, ..Default::default() }).await;
    assert_eq!(code, TrailErrorCode::Unauthenticated);
}

#[tokio::test]
async fn a_mismatched_runner_instance_in_pong_never_becomes_ready() {
    let code = refused(Options { runner_instance: "other-runner", ..Default::default() }).await;
    assert_eq!(code, TrailErrorCode::RunnerIncompatible);
}

#[tokio::test]
async fn a_ping_timeout_poisons_the_connection_without_retry() {
    let (fixture, connection) = connected(Options { maximum_ping_responses: 1, ..Default::default() }).await;
    let pinging = ping(&connection);
    fixture.runner.wait_until(|counts| counts.ping == 2).await;
    // The exchange bound and the caller's timer both wait on the clock.
    fixture.clock.wait_for_pending_sleeps(2).await;
    fixture.clock.advance_by(5 * SECOND);
    let error = pinging.await.expect("joined").expect_err("timed out");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    fixture.socket_closed().await;
    assert_eq!(fixture.runner.counts().ping, 2);
    assert_eq!(fixture.closes(), (1, 1));
}

#[tokio::test]
async fn dropping_an_admitted_ping_closes_the_generation() {
    let (fixture, connection) = connected(Options { maximum_ping_responses: 1, ..Default::default() }).await;
    let pinging = ping(&connection);
    fixture.runner.wait_until(|counts| counts.ping == 2).await;
    pinging.abort();
    fixture.socket_closed().await;
    assert_eq!(fixture.runner.counts().ping, 2);
    assert_eq!(fixture.closes(), (1, 1));
}

#[tokio::test]
async fn geometry_and_perception_serialize_complete_exchanges() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    let geometry_read = screen(&connection);
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    let perception_read = perceive(&connection);
    // The screen answer is withheld: were exchanges not serialized, perception would arrive now.
    settle().await;
    assert_eq!(fixture.runner.counts().perception, 0);

    fixture.runner.screen_release.add_permits(1);
    let geometry = geometry_read.await.expect("joined").expect("geometry");
    let observation = perception_read.await.expect("joined").expect("observation");
    assert_eq!(geometry.pixel_size, Some(ScreenPixelSize::new(200, 400).expect("size")));
    assert_eq!(observation.application_id, APPLICATION);
    assert_eq!(observation.nodes.iter().map(|node| node.index).collect::<Vec<_>>(), [0, 1]);
    let counts = fixture.runner.counts();
    assert_eq!((counts.screen, counts.perception), (1, 1));
    assert_eq!(fixture.runner.maximum_concurrent_output.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn accessibility_and_clipboard_share_the_request_gate() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    let geometry_read = screen(&connection);
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    let tree = spawn(&connection, |connection| async move { connection.capture_accessibility_tree(3000, 60).await });
    let clipboard = spawn(&connection, |connection| async move { connection.read_clipboard().await });
    settle().await;
    let counts = fixture.runner.counts();
    assert_eq!((counts.tree, counts.clipboard_read), (0, 0));

    fixture.runner.screen_release.add_permits(1);
    geometry_read.await.expect("joined").expect("geometry");
    let tree = tree.await.expect("joined").expect("tree");
    assert_eq!(tree.nodes.iter().map(|node| node.index).collect::<Vec<_>>(), [0, 1]);
    assert_eq!(clipboard.await.expect("joined").expect("text"), "Runner clipboard 👋");

    let point = NormalizedPoint::new(0.5, 0.5).expect("point");
    let hit = connection.hit_test_accessibility(point, 3000, 60).await.expect("hit");
    assert!(connection.supports_clipboard_tools().await.expect("support"));
    assert!(connection.supports_clipboard_write().await.expect("support"));
    let written = connection.write_clipboard("novo valor".into()).await.expect("written");
    assert_eq!(hit.node.expect("node").label.as_deref(), Some("Continue"));
    assert_eq!(written, "novo valor".len());
    let counts = fixture.runner.counts();
    assert_eq!((counts.tree, counts.clipboard_read), (1, 1));
    assert_eq!((counts.hit_test, counts.clipboard_support, counts.clipboard_write), (1, 1, 1));
}

async fn assert_warm(fixture: &Fixture, connection: &AndroidRunnerConnection) {
    connection.ping().await.expect("warm");
    assert_eq!(fixture.runner.counts().ping, 2);
    assert_eq!(fixture.socket.close_count(), 0);
}

#[tokio::test]
async fn input_returns_a_fenced_acknowledgement_on_the_warm_channel() {
    let back = physical('e', PhysicalInputAction::Back { best_effort: false });
    for action in [home(), back] {
        let (fixture, connection) = connected(Options::default()).await;
        let result = connection.perform_input(action).await.expect("performed");
        assert!(result.resolution.is_none());
        assert_eq!((result.resolution_nanoseconds, result.dispatch_nanoseconds), (0, 42));
        assert_eq!(fixture.runner.counts().action, 1);
        assert_warm(&fixture, &connection).await;
    }
}

#[tokio::test]
async fn interactive_pointer_phases_are_acknowledged_in_order() {
    use InteractivePointerPhase::{Began, Ended, Moved};
    let (fixture, connection) = connected(Options::default()).await;
    for (sequence, phase, x, y) in [(1, Began, 0.25, 0.30), (2, Moved, 0.50, 0.55), (3, Ended, 0.75, 0.80)] {
        let point = NormalizedPoint::new(x, y).expect("point");
        let contact = InteractivePointerContact::new(0, phase, point).expect("contact");
        let event = InteractivePointerEvent::new("gesture-1", sequence, vec![contact]).expect("event");
        connection.perform_interactive_pointer(event).await.expect("acknowledged");
    }
    assert_eq!(fixture.runner.counts().pointer, 3);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn an_authenticated_rejection_preserves_the_warm_channel() {
    let cases = [
        ("target_not_found", "The requested element was not found.", TrailErrorCode::TargetNotFound),
        (
            "application_context_changed",
            "The foreground Android package changed before mutation.",
            TrailErrorCode::ApplicationContextChanged,
        ),
        ("timeout", "Target resolution timed out before mutation.", TrailErrorCode::Timeout),
    ];
    for (code, message, expected) in cases {
        let answer = ActionAnswer::Error(code, message);
        let (fixture, connection) = connected(Options { action: answer, ..Default::default() }).await;
        let error = connection.perform_input(missing_element_tap()).await.expect_err("rejected");
        assert_eq!(error.code, expected);
        assert_eq!(error.detail_value("origin"), Some("authenticated-android-runner"));
        assert_eq!(fixture.runner.counts().action, 1);
        assert_warm(&fixture, &connection).await;
    }
}

#[tokio::test]
async fn a_lost_action_acknowledgement_becomes_unknown_and_closes() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Silent, ..Default::default() }).await;
    let action = home();
    let action_id = action.action_id.clone();
    let performing = perform(&connection, action);
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    // Response timeout, key dispatch and both window synchronizations.
    fixture.clock.advance_by(17 * SECOND);
    let error = performing.await.expect("joined").expect_err("unknown");
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(error.detail_value("actionId"), Some(action_id.as_str()));
    let fenced = connection.ping().await.expect_err("fenced");
    assert_eq!(fenced.code, TrailErrorCode::RunnerUnavailable);
    let shutdown = connection.shutdown().await;
    assert!(shutdown.resource_absence_proven && shutdown.failures.is_empty());
    assert_eq!(fixture.runner.counts().action, 1);
    assert_eq!(fixture.closes(), (1, 1));
}

#[tokio::test]
async fn a_runner_already_gone_does_not_fail_the_shutdown() {
    let (fixture, connection) = connected(Options::default()).await;
    fixture.socket.close().await.expect("closed");
    let shutdown = connection.shutdown().await;
    assert!(shutdown.resource_absence_proven && shutdown.failures.is_empty());
    assert_eq!(fixture.runner.counts().shutdown, 0);
    assert_eq!(fixture.forward.close_count(), 1);
}

#[tokio::test]
async fn an_uncertain_action_fences_queued_mutations() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Silent, ..Default::default() }).await;
    let first = perform(&connection, home());
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    // Its own deadline outlasts the first action's, so the fence ends it.
    let queued = perform(&connection, long_press(10_000));
    fixture.clock.wait_for_pending_sleeps(2).await;
    fixture.clock.advance_by(17 * SECOND);
    let first = first.await.expect("joined").expect_err("unknown");
    assert_eq!(first.code, TrailErrorCode::ActionOutcomeUnknown);
    let queued = queued.await.expect("joined").expect_err("fenced");
    assert_eq!(queued.code, TrailErrorCode::RunnerUnavailable);
    assert_eq!(fixture.runner.counts().action, 1);
    assert_eq!(fixture.socket.close_count(), 1);
}

#[tokio::test]
async fn action_deadlines_cover_long_presses_and_text() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
    let typing = physical('c', PhysicalInputAction::TypeFocused { text: "Trail input".into() });
    // Each acknowledgement arrives after the plain response timeout (5 s), inside the longer
    // deadline its action earns.
    for (number, action) in [long_press(250), typing].into_iter().enumerate() {
        let performing = perform(&connection, action);
        fixture.runner.wait_until(|counts| counts.action == number + 1).await;
        fixture.clock.wait_for_pending_sleeps(1).await;
        fixture.clock.advance_by(6 * SECOND);
        fixture.runner.action_release.add_permits(1);
        performing.await.expect("joined").expect("performed");
    }
    assert_eq!(fixture.runner.counts().action, 2);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn key_deadlines_cover_window_transitions_without_dispatching_twice() {
    let key = PhysicalInputAction::PressKey { key: trail_runtime::InputKey::ArrowLeft, modifiers: Default::default() };
    let back = PhysicalInputAction::Back { best_effort: false };
    for action in [PhysicalInputAction::Home, back, PhysicalInputAction::AppSwitcher, key] {
        let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
        let performing = perform(&connection, physical('e', action));
        fixture.runner.wait_until(|counts| counts.action == 1).await;
        fixture.clock.wait_for_pending_sleeps(1).await;
        fixture.clock.advance_by(11 * SECOND);
        settle().await;
        fixture.runner.action_release.add_permits(1);
        performing.await.expect("joined").expect("acknowledged");
        assert_eq!(fixture.runner.counts().action, 1);
        assert_warm(&fixture, &connection).await;
    }
}

#[tokio::test]
async fn touch_deadline_allows_window_transitions_without_sending_a_second_tap() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
    let tap =
        element_tap(ElementTargetSelectors { accessibility_identifier: Some("details".into()), ..Default::default() });
    let performing = perform(&connection, tap);
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;

    // Android can wait for a window transition on both DOWN and UP.
    fixture.clock.advance_by(11 * SECOND);
    settle().await;
    fixture.runner.action_release.add_permits(1);
    let result = performing.await.expect("joined").expect("acknowledged");
    assert_eq!(result.resolution.unwrap().method, InputResolutionMethod::NativeElement);
    assert_eq!(fixture.runner.counts().action, 1);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn touch_deadline_allows_both_presses_of_a_double_tap() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
    let point = NormalizedPoint::new(0.5, 0.5).expect("point");
    let performing = perform(&connection, physical('f', PhysicalInputAction::DoubleTap { point }));
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    fixture.clock.advance_by(21 * SECOND);
    settle().await;
    fixture.runner.action_release.add_permits(1);
    performing.await.expect("joined").expect("acknowledged");
    assert_eq!(fixture.runner.counts().action, 1);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn touch_deadline_still_fences_the_connection_when_the_reply_is_lost() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Silent, ..Default::default() }).await;
    let performing = perform(&connection, missing_element_tap());
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    fixture.clock.advance_by(17 * SECOND);
    let error = performing.await.expect("joined").expect_err("missing reply");
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(connection.ping().await.unwrap_err().code, TrailErrorCode::RunnerUnavailable);
    assert_eq!(fixture.runner.counts().action, 1);
}

#[tokio::test]
async fn a_stable_only_target_fails_before_dispatch() {
    let (fixture, connection) = connected(Options::default()).await;
    let action = element_tap(ElementTargetSelectors {
        stable_id: Some(format!("stable-{}", "a".repeat(64))),
        ..Default::default()
    });
    let error = connection.perform_input(action).await.expect_err("refused");
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(fixture.runner.counts().action, 0);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn dropping_queued_input_stays_pre_dispatch() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    let geometry_read = screen(&connection);
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    let performing = perform(&connection, home());
    settle().await;
    performing.abort();
    assert!(performing.await.expect_err("aborted").is_cancelled());
    fixture.runner.screen_release.add_permits(1);
    geometry_read.await.expect("joined").expect("geometry");
    assert_warm(&fixture, &connection).await;
    assert_eq!(fixture.runner.counts().action, 0);
}

/// A screen read that outlives the 5 s response timeout.
async fn abandon_a_screen_read(fixture: &Fixture, connection: &Arc<AndroidRunnerConnection>) -> TrailError {
    let stalled = screen(connection);
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    fixture.clock.wait_for_sleep_until(5 * SECOND).await;
    // The drain bound and the caller's timer both wait on the clock.
    fixture.clock.wait_for_pending_sleeps(2).await;
    fixture.clock.advance_by(5 * SECOND);
    stalled.await.expect("joined").expect_err("abandoned")
}

#[tokio::test]
async fn a_slow_read_is_abandoned_and_drained() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    let error = abandon_a_screen_read(&fixture, &connection).await;
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.is_abandoned_runner_read() && error.spares_session());
    assert_eq!(fixture.socket.close_count(), 0);

    // The late answer is consumed by the drain; the next read gets its own.
    fixture.runner.screen_release.add_permits(1);
    let observation = connection.capture_perception(request()).await.expect("observation");
    assert_eq!(observation.application_id, APPLICATION);
    let counts = fixture.runner.counts();
    assert_eq!((counts.screen, counts.perception), (1, 1));
    assert_eq!(fixture.closes(), (0, 0));
}

#[tokio::test]
async fn a_read_queued_behind_a_drain_is_withdrawn_before_dispatch() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    abandon_a_screen_read(&fixture, &connection).await;
    // Still draining (one pending sleep); the queued read adds its timer.
    let queued = perceive(&connection);
    fixture.clock.wait_for_sleep_until(10 * SECOND).await;
    fixture.clock.advance_by(5 * SECOND);
    let error = queued.await.expect("joined").expect_err("withdrawn");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.is_abandoned_runner_read());
    assert_eq!(fixture.runner.counts().perception, 0);

    fixture.runner.screen_release.add_permits(1);
    connection.ping().await.expect("warm");
    assert_eq!(fixture.runner.counts().perception, 0);
    assert_eq!(fixture.socket.close_count(), 0);
}

#[tokio::test]
async fn an_action_queued_behind_a_slow_read_keeps_its_whole_deadline() {
    let options = Options { block_screen: true, action: ActionAnswer::Blocked, ..Default::default() };
    let (fixture, connection) = connected(options).await;
    abandon_a_screen_read(&fixture, &connection).await;
    // Home waits for all but 100 ms of its 17 s queue window.
    let performing = perform(&connection, home());
    fixture.clock.wait_for_sleep_until(22 * SECOND).await;
    fixture.clock.advance_by(16_900_000_000);
    fixture.runner.screen_release.add_permits(1);
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    // Past the deadline counted from the call, inside the one counted from dispatch.
    fixture.clock.advance_by(600_000_000);
    fixture.runner.action_release.add_permits(1);
    performing.await.expect("joined").expect("performed");
    assert_eq!(fixture.closes(), (0, 0));
}

#[tokio::test]
async fn ping_queued_behind_input_waits_for_the_acknowledgement() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
    let input = perform(&connection, long_press(250));
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    let probe = ping(&connection);
    fixture.clock.wait_for_sleep_until(5 * SECOND).await;
    fixture.clock.advance_by(11 * SECOND);
    settle().await;
    assert!(!probe.is_finished());
    assert_eq!(fixture.runner.counts().ping, 1);

    fixture.runner.action_release.add_permits(1);
    input.await.expect("joined").expect("input");
    probe.await.expect("joined").expect("pong");
    assert_eq!(fixture.runner.counts().ping, 2);
    assert_eq!(fixture.runner.counts().action, 1);
    assert_eq!(fixture.closes(), (0, 0));
}

#[tokio::test]
async fn a_read_behind_input_still_times_out_from_its_own_dispatch() {
    let options = Options { block_screen: true, action: ActionAnswer::Blocked, ..Default::default() };
    let (fixture, connection) = connected(options).await;
    let input = perform(&connection, long_press(250));
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    let read = screen(&connection);
    fixture.clock.wait_for_sleep_until(5 * SECOND).await;
    fixture.clock.advance_by(6 * SECOND);
    settle().await;
    assert!(!read.is_finished());

    fixture.runner.action_release.add_permits(1);
    input.await.expect("joined").expect("input");
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    fixture.clock.wait_for_sleep_until(11 * SECOND).await;
    fixture.clock.advance_by(5 * SECOND);
    let error = read.await.expect("joined").expect_err("timeout");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.spares_session());
    fixture.runner.screen_release.add_permits(1);
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn a_ping_queued_behind_an_uncertain_action_never_reaches_the_runner() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Silent, ..Default::default() }).await;
    let input = perform(&connection, missing_element_tap());
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    let probe = ping(&connection);
    fixture.clock.wait_for_sleep_until(5 * SECOND).await;
    fixture.clock.advance_by(6 * SECOND);
    settle().await;
    assert!(!probe.is_finished());
    fixture.clock.advance_by(11 * SECOND);
    let error = input.await.expect("joined").expect_err("unknown outcome");
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(probe.await.expect("joined").is_err());
    assert_eq!(fixture.runner.counts().ping, 1);
    assert_eq!(fixture.runner.counts().action, 1);
    fixture.socket_closed().await;
}

#[tokio::test]
async fn a_long_text_request_does_not_lend_its_entire_deadline_to_a_ping() {
    let (fixture, connection) = connected(Options { action: ActionAnswer::Blocked, ..Default::default() }).await;
    let action = physical('e', PhysicalInputAction::TypeFocused { text: "a".repeat(200) });
    let input = perform(&connection, action);
    fixture.runner.wait_until(|counts| counts.action == 1).await;
    let probe = ping(&connection);
    fixture.clock.wait_for_sleep_until(5 * SECOND).await;
    fixture.clock.advance_by(6 * SECOND);
    settle().await;
    fixture.clock.advance_by(19 * SECOND);
    settle().await;
    assert!(probe.is_finished());
    let error = probe.await.expect("joined").expect_err("withdrew the queued probe");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.is_abandoned_runner_read() && error.spares_session());
    assert_eq!(fixture.runner.counts().ping, 1);
    fixture.runner.action_release.add_permits(1);
    input.await.expect("joined").expect("input");
    assert_warm(&fixture, &connection).await;
}

#[tokio::test]
async fn a_ping_dispatched_late_and_never_answered_still_closes() {
    let options = Options { maximum_ping_responses: 1, block_screen: true, ..Default::default() };
    let (fixture, connection) = connected(options).await;
    abandon_a_screen_read(&fixture, &connection).await;
    let pinging = ping(&connection);
    fixture.clock.wait_for_sleep_until(10 * SECOND).await;
    fixture.clock.advance_by(4_900_000_000);
    fixture.runner.screen_release.add_permits(1);
    fixture.runner.wait_until(|counts| counts.ping == 2).await;
    fixture.clock.advance_by(5 * SECOND);
    let error = pinging.await.expect("joined").expect_err("timed out");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(!error.spares_session());
    fixture.socket_closed().await;
    assert_eq!(fixture.socket.close_count(), 1);
}

#[tokio::test]
async fn dropping_a_dispatched_read_drains_it_without_closing() {
    let (fixture, connection) = connected(Options { block_screen: true, ..Default::default() }).await;
    let geometry_read = screen(&connection);
    fixture.runner.wait_until(|counts| counts.screen == 1).await;
    geometry_read.abort();
    assert!(geometry_read.await.expect_err("aborted").is_cancelled());
    fixture.runner.screen_release.add_permits(1);
    connection.ping().await.expect("warm");
    assert_eq!(fixture.socket.close_count(), 0);
}
