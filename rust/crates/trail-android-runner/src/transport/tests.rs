use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailErrorCode, testing::FakeRuntimeClock};

use super::*;
use crate::forward::{AndroidRunnerADBForwardController, AndroidRunnerForwardControlling};
use crate::protocol::AndroidRunnerPrivateProtocolError as ProtocolError;
use crate::test_support::{
    FailingConnector, RecordingForward, RecordingRunner, ScriptedSocket, command_result, lease, transport,
};

const SECOND: Duration = Duration::from_secs(1);
const CONTROL: usize = Protocol::MAXIMUM_CONTROL_FRAME_SIZE;
const PERCEPTION: usize = Protocol::MAXIMUM_TOOL_FRAME_SIZE;

fn frame(body: &[u8]) -> Vec<u8> {
    Protocol::frame(body, PERCEPTION).expect("frame")
}

fn channel(chunks: Vec<Vec<u8>>) -> (AndroidRunnerTransport, Arc<ScriptedSocket>) {
    let socket = ScriptedSocket::new(chunks, None);
    (transport(socket.clone(), Arc::default()), socket)
}

#[tokio::test]
async fn adb_forward_uses_structured_argv_and_parses_the_port() {
    let runner = RecordingRunner::new(vec![command_result(0, "43127\n", "")]);
    let controller = AndroidRunnerADBForwardController::new("/sdk/platform-tools/adb", runner.clone());
    let opened = controller.open("emulator-5554", 38181, SECOND).await.expect("lease");
    assert_eq!((opened.local_port, opened.guest_port), (43127, 38181));
    let command = &runner.commands()[0];
    assert_eq!(command.executable.to_str(), Some("/sdk/platform-tools/adb"));
    assert_eq!(command.arguments, ["-s", "emulator-5554", "forward", "tcp:0", "tcp:38181"]);
}

async fn close_forward(removal: i32, listing: i32, output: &str) -> (SessionTeardownReport, usize) {
    let runner = RecordingRunner::new(vec![
        command_result(removal, "", "no such transport"),
        command_result(listing, output, ""),
    ]);
    let controller = AndroidRunnerADBForwardController::new("adb", runner.clone());
    let report = controller.close(&lease(), SECOND).await;
    (report, runner.commands().len())
}

#[tokio::test]
async fn a_forward_that_is_not_listed_is_gone_even_when_its_removal_was_refused() {
    let (report, commands) = close_forward(1, 0, "other-serial tcp:44001 tcp:38181\n").await;
    assert!(report.resource_absence_proven);
    assert_eq!((report.failures.len(), commands), (0, 2));
}

#[tokio::test]
async fn forward_teardown_is_proven_when_the_transport_vanished() {
    assert!(close_forward(1, 0, "").await.0.resource_absence_proven);
}

#[tokio::test]
async fn forward_teardown_is_not_proven_while_any_transport_lists_the_port() {
    let listed = "adb-OTHER._adb-tls-connect._tcp tcp:43127 tcp:38181\n";
    assert!(!close_forward(1, 0, listed).await.0.resource_absence_proven);
}

#[tokio::test]
async fn forward_teardown_is_not_proven_when_the_listing_fails() {
    assert!(!close_forward(1, 1, "").await.0.resource_absence_proven);
}

#[tokio::test]
async fn framing_tolerates_fragmented_reads_and_writes_one_frame() {
    let framed = frame(b"response");
    let chunks = vec![framed[..1].to_vec(), framed[1..3].to_vec(), framed[3..].to_vec()];
    let (transport, socket) = channel(chunks);
    assert_eq!(transport.receive_body(CONTROL).await.expect("body"), b"response");
    transport.send_body(b"request", CONTROL).await.expect("sent");
    assert_eq!(socket.writes(), [frame(b"request")]);
}

fn push_body(name: &str) -> Vec<u8> {
    format!(
        r#"{{"version":{{"major":0,"minor":2}},"type":"runner.{name}.changed","payload":{{"runnerInstanceID":"runner-1"}}}}"#
    )
    .into_bytes()
}

#[tokio::test]
async fn the_ui_changed_push_is_a_signal_never_a_response() {
    let push = push_body("ui");
    let response =
        br#"{"version":{"major":0,"minor":2},"type":"runner.pong","requestID":"r1","payload":{"runnerInstanceID":"runner-1"}}"#;
    let (transport, _) = channel(vec![frame(&push), frame(response), frame(&push)]);
    let mut changes = transport.pushes(AndroidRunnerPush::UiChanged);
    assert_eq!(transport.receive_body(CONTROL).await.expect("body"), response);
    assert!(changes.next().await.is_some());
    transport.close().await;
    // The stream ends with the channel.
    while changes.next().await.is_some() {}
}

#[tokio::test]
async fn each_push_has_its_own_wire_names_and_signal() {
    let cases = [
        (AndroidRunnerPush::RegionalChanged, "regional"),
        (AndroidRunnerPush::SettingsChanged, "settings"),
        (AndroidRunnerPush::HingeChanged, "hinge"),
        (AndroidRunnerPush::LocationChanged, "location"),
        (AndroidRunnerPush::ScreenReaderChanged, "screen-reader"),
    ];
    for (push, name) in cases {
        assert_eq!(push.request_type(), format!("runner.{name}.subscribe"));
        assert_eq!(push.answer_type(), format!("runner.{name}.subscribed"));
        assert_eq!(Protocol::push(&push_body(name)), Some(push));
        let with_request = format!(r#"{{"type":"runner.{name}.changed","requestID":"r1","payload":{{}}}}"#);
        assert_eq!(Protocol::push(with_request.as_bytes()), None);

        let (transport, _) = channel(vec![frame(&push_body(name))]);
        let other = if push == AndroidRunnerPush::UiChanged {
            AndroidRunnerPush::HingeChanged
        } else {
            AndroidRunnerPush::UiChanged
        };
        let mut silent = transport.pushes(other);
        let mut changes = transport.pushes(push);
        assert!(changes.next().await.is_some());
        transport.close().await;
        // The other signal saw nothing and ends with the channel.
        assert!(silent.next().await.is_none());
        while changes.next().await.is_some() {}
    }
}

#[test]
fn a_response_is_never_mistaken_for_the_push() {
    let is_push = |text: &str| Protocol::push(text.as_bytes()) == Some(AndroidRunnerPush::UiChanged);
    assert!(is_push(r#"{"type":"runner.ui.changed","payload":{}}"#));
    assert!(!is_push(r#"{"type":"runner.ui.changed","requestID":"r1","payload":{}}"#));
    assert!(!is_push(r#"{"type":"runner.pong","requestID":"r1","payload":{}}"#));
    assert!(!is_push("not json"));
}

#[tokio::test]
async fn only_an_explicit_tools_send_may_cross_the_control_limit() {
    let body = vec![0x41; CONTROL + 1];
    let (transport, socket) = channel(Vec::new());
    let refused = transport.send_body(&body, CONTROL).await;
    assert!(matches!(refused, Err(AndroidRunnerError::Protocol(_))));
    assert!(socket.writes().is_empty());
    transport.send_body(&body, PERCEPTION).await.expect("sent");
    assert_eq!(socket.writes(), [frame(&body)]);
}

#[tokio::test]
async fn only_an_explicit_perception_receive_may_cross_the_control_limit() {
    let body = vec![0x5A; CONTROL + 1];
    let (control, _) = channel(vec![frame(&body)]);
    assert_eq!(control.receive_body(CONTROL).await, Err(AndroidRunnerError::Protocol(ProtocolError::FrameTooLarge)));
    let (perception, _) = channel(vec![frame(&body)]);
    assert_eq!(perception.receive_body(PERCEPTION).await.expect("body"), body);
}

#[tokio::test]
async fn rejects_an_over_ceiling_prefix_before_reading_a_body() {
    let prefix = u32::try_from(PERCEPTION + 1).expect("fits").to_be_bytes().to_vec();
    let (transport, socket) = channel(vec![prefix]);
    assert_eq!(
        transport.receive_body(PERCEPTION).await,
        Err(AndroidRunnerError::Protocol(ProtocolError::FrameTooLarge))
    );
    assert_eq!(socket.read_maximums(), [4]);
}

#[tokio::test]
async fn teardown_is_idempotent_and_removes_its_forward_once() {
    let socket = ScriptedSocket::new(Vec::new(), None);
    let forward = Arc::new(RecordingForward::default());
    let transport = transport(socket.clone(), forward.clone());
    let (first, second) = tokio::join!(transport.close(), transport.close());
    assert!(first.resource_absence_proven && second.resource_absence_proven);
    assert_eq!((socket.close_count(), forward.close_count()), (1, 1));
}

#[tokio::test]
async fn a_failed_tcp_connect_rolls_back_the_forward() {
    let forward = Arc::new(RecordingForward::default());
    let clock = FakeRuntimeClock::new(0);
    let opened = AndroidRunnerTransport::open(
        "emulator-5554",
        38181,
        forward.clone(),
        Arc::new(FailingConnector),
        SECOND,
        &clock,
    )
    .await;
    match opened {
        Err(AndroidRunnerTransportOpenError::Setup(failure)) => {
            assert_eq!(failure.error.code, TrailErrorCode::RunnerUnavailable);
            assert!(failure.resource_absence_proven);
        }
        _ => panic!("expected a setup failure"),
    }
    assert_eq!((forward.open_count(), forward.close_count()), (1, 1));
}
