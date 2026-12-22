use serde_json::json;
use trail_api::{NormalizedPoint, ProtocolVersion};

use super::*;
use crate::Surface;

use ScreenStreamChunkKind::{Configuration, Delta, Keyframe};

const CURRENT: ProtocolVersion = ProtocolVersion::CURRENT;

async fn next(events: &mut ScreenStreamEvents) -> ScreenStreamEvent {
    events.next().await.unwrap().expect("an event")
}

async fn next_chunk(events: &mut ScreenStreamEvents) -> EncodedScreenChunk {
    match next(events).await {
        ScreenStreamEvent::Chunk(chunk) => chunk,
        other => panic!("expected a chunk, got {other:?}"),
    }
}

async fn next_opened(events: &mut ScreenStreamEvents) -> ScreenStreamOpened {
    match next(events).await {
        ScreenStreamEvent::Opened(opened) => opened,
        other => panic!("expected opened, got {other:?}"),
    }
}

async fn next_closed(events: &mut ScreenStreamEvents) -> ScreenStreamClosed {
    match next(events).await {
        ScreenStreamEvent::Closed(closed) => closed,
        other => panic!("expected closed, got {other:?}"),
    }
}

async fn failure(events: &mut ScreenStreamEvents) -> TrailClientError {
    events.next().await.expect_err("a failure")
}

async fn expect_terminal_close_error(stream: &ScreenStream, code: TrailClientErrorCode) {
    assert_eq!(stream.close().await.expect_err("the terminal error").code, code);
}

async fn expect_active_protocol_mismatch(socket: Arc<FakeSocket>) {
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;
    assert_eq!(failure(&mut events).await.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(socket.close_count(), 1);
}

fn drain(stream: &ScreenStream) -> tokio::task::JoinHandle<TrailClientResult<()>> {
    let mut events = stream.events();
    tokio::spawn(async move {
        while events.next().await?.is_some() {}
        Ok(())
    })
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint { x, y }
}

fn contact(id: u8, phase: ScreenPointerPhase, x: f64, y: f64) -> ScreenPointerContact {
    ScreenPointerContact::new(id, phase, point(x, y)).unwrap()
}

#[tokio::test]
async fn hevc_chunks_in_avcc_framing_pass_media_validation() {
    let steps = [(Configuration, 1), (Keyframe, 2), (Delta, 3)].map(|(kind, sequence)| {
        media(ScreenStreamBinaryCodec::encode(&chunk(kind, sequence, 1, ScreenStreamCodec::Hevc)).unwrap().to_vec())
    });
    let stream = open_socket(&FakeSocket::after_open(steps)).await;
    let mut events = stream.events();
    next_opened(&mut events).await;
    for kind in [Configuration, Keyframe] {
        let chunk = next_chunk(&mut events).await;
        assert_eq!((chunk.codec, chunk.kind), (ScreenStreamCodec::Hevc, kind));
    }
}

#[tokio::test]
async fn open_sends_a_stable_identity_and_publishes_readiness_without_a_payload_queue() {
    let socket = FakeSocket::after_open([
        media(frame(Configuration, 1)),
        media(frame(Keyframe, 2)),
        text(2, "stream.statistics", "stats", json!({ "statistics": statistics() })),
        text(3, "stream.closed", "terminal", json!({ "reason": "invalidated" })),
    ]);
    let stream = open_socket(&socket).await;
    assert_eq!(socket.receive_count(), 1);
    let mut events = stream.events();

    let opened = next_opened(&mut events).await;
    assert_eq!(socket.receive_count(), 1);
    assert_eq!(next_chunk(&mut events).await.kind, Configuration);
    let key = next_chunk(&mut events).await;
    assert_eq!(key.kind, Keyframe);
    let ScreenStreamEvent::Ready(ready) = next(&mut events).await else { panic!("expected ready") };
    let ScreenStreamEvent::Statistics(observed) = next(&mut events).await else { panic!("expected statistics") };
    let closed = next_closed(&mut events).await;

    assert_eq!(opened, stream.opened);
    assert!(!opened.reconnected);
    assert_eq!((ready.epoch, ready.sequence), (key.epoch, key.sequence));
    assert_eq!(serde_json::to_value(&observed).unwrap(), statistics());
    assert_eq!(closed.reason, ScreenStreamCloseReason::Invalidated);
    assert_eq!(events.next().await.unwrap(), None);

    let open = socket.sent().remove(0);
    assert_eq!(open["type"], "stream.open");
    assert_eq!(open["deviceId"], DEVICE_ID);
    assert_eq!(open["clientKind"], "test");
    assert_eq!(open["clientInstanceId"], "stream-client-test");
    assert_eq!(open.get("watch"), None);
}

#[tokio::test]
async fn a_human_device_selector_resolves_once_and_reconnects_with_the_canonical_identity() {
    let first = FakeSocket::after_open([Step::Failure(disconnect())]);
    let second = FakeSocket::with(|socket| socket.identity = SECOND);
    let factory = FakeFactory::sockets([&first, &second]);
    let stream = open_with(&factory, Arc::default(), "7219", OLD_VERSION).await.unwrap();
    let mut events = stream.events();

    next(&mut events).await;
    next(&mut events).await;
    let reopened = next_opened(&mut events).await;

    assert_eq!(stream.opened.device_id, DEVICE_ID);
    assert_eq!(reopened.device_id, DEVICE_ID);
    assert_eq!(first.sent()[0]["deviceId"], "7219");
    assert_eq!(second.sent()[0]["deviceId"], DEVICE_ID);
    stream.close().await.unwrap();
}

#[tokio::test]
async fn a_retryable_disconnect_reconnects_with_the_same_public_sequence() {
    let first = FakeSocket::after_open([Step::Failure(disconnect())]);
    let second = FakeSocket::with(|socket| socket.identity = SECOND);
    let factory = FakeFactory::sockets([&first, &second]);
    let clock = Arc::new(RecordingClock::default());
    let stream = open_with(&factory, clock.clone(), DEVICE_ID, OLD_VERSION).await.unwrap();
    let mut events = stream.events();

    next_opened(&mut events).await;
    let ScreenStreamEvent::Reconnecting(reconnect) = next(&mut events).await else { panic!("expected reconnecting") };
    let reopened = next_opened(&mut events).await;

    assert_eq!(reconnect.attempt, 1);
    assert_eq!(reconnect.delay_milliseconds, 0);
    assert_eq!(reconnect.cause, TrailClientErrorCode::DaemonUnavailable);
    assert!(reopened.reconnected);
    assert_eq!(reopened.stream_id, SECOND.stream_id);
    assert_eq!(factory.connect_count(), 2);
    assert_eq!(clock.sleeps(), [0]);
    assert_eq!(first.close_count(), 1);

    stream.close().await.unwrap();
    assert_eq!(second.close_count(), 1);
}

#[tokio::test]
async fn reconnect_uses_only_the_four_delays_and_then_terminates() {
    let initial = FakeSocket::after_open([Step::Failure(disconnect())]);
    let mut actions = vec![Action::Socket(initial)];
    actions.extend((0..4).map(|_| Action::Failure(disconnect())));
    let factory = FakeFactory::new(actions);
    let clock = Arc::new(RecordingClock::default());
    let stream = open_with(&factory, clock.clone(), DEVICE_ID, OLD_VERSION).await.unwrap();
    let mut events = stream.events();

    next_opened(&mut events).await;
    for attempt in 1..=4 {
        let ScreenStreamEvent::Reconnecting(event) = next(&mut events).await else { panic!("expected reconnecting") };
        assert_eq!(event.attempt, attempt);
    }
    let error = failure(&mut events).await;

    assert_eq!(error.code, TrailClientErrorCode::DaemonUnavailable);
    assert!(error.retryable);
    assert_eq!(clock.sleeps(), [0, 100_000_000, 300_000_000, 800_000_000]);
    assert_eq!(factory.connect_count(), 5);
}

#[tokio::test]
async fn reconnect_never_starts_another_socket_after_its_budget_expires() {
    let initial = FakeSocket::after_open([Step::Failure(disconnect())]);
    let factory = FakeFactory::new([Action::Socket(initial.clone()), Action::Failure(disconnect())]);
    let clock = Arc::new(RecordingClock::default());
    let stream = open_with(&factory, clock.clone(), DEVICE_ID, OLD_VERSION).await.unwrap();
    let mut events = stream.events();
    next(&mut events).await;
    assert!(matches!(next(&mut events).await, ScreenStreamEvent::Reconnecting(_)));

    clock.advance(ScreenStreamProtocol::RECONNECT_WINDOW_NANOSECONDS + 1);
    assert_eq!(failure(&mut events).await.code, TrailClientErrorCode::Timeout);
    assert_eq!(factory.connect_count(), 1);
    assert_eq!(initial.close_count(), 1);
}

#[tokio::test]
async fn non_retryable_failures_are_terminal_and_never_reconnect() {
    let bad_frame = TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "bad frame");
    let socket = FakeSocket::after_open([Step::Failure(bad_frame)]);
    let factory = FakeFactory::sockets([&socket]);
    let stream = open_stream(&factory).await.unwrap();
    let mut events = stream.events();
    next(&mut events).await;

    assert_eq!(failure(&mut events).await.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(factory.connect_count(), 1);
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn events_of_another_protocol_version_are_rejected() {
    let other = ProtocolVersion { major: 0, minor: 4 };
    let socket = FakeSocket::after_open([Step::Text(event(
        FIRST,
        other,
        2,
        "stream.statistics",
        "stats",
        json!({ "statistics": statistics() }),
    ))]);
    expect_active_protocol_mismatch(socket).await;
}

#[tokio::test]
async fn a_media_sequence_regression_fails_closed() {
    let socket = FakeSocket::after_open([media(frame(Configuration, 8)), media(frame(Configuration, 8))]);
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;
    next(&mut events).await;

    let error = failure(&mut events).await;
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("media_sequence"));
    assert_eq!(socket.close_count(), 1);
    expect_terminal_close_error(&stream, TrailClientErrorCode::ProtocolMismatch).await;
    expect_terminal_close_error(&stream, TrailClientErrorCode::ProtocolMismatch).await;
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn dropping_the_stream_closes_its_socket() {
    let socket = FakeSocket::with(|_| {});
    let stream = open_socket(&socket).await;

    drop(stream);
    socket.wait_until_closed().await;
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn a_stale_media_epoch_and_a_stale_session_generation_fail_closed() {
    let frames = [(1, 2), (2, 1)].map(|(sequence, epoch)| {
        let chunk = chunk(Configuration, sequence, epoch, ScreenStreamCodec::H264);
        media(ScreenStreamBinaryCodec::encode(&chunk).unwrap().to_vec())
    });
    let stream = open_socket(&FakeSocket::after_open(frames)).await;
    let mut events = stream.events();
    next(&mut events).await;
    next(&mut events).await;
    let error = failure(&mut events).await;
    assert_eq!(error.detail_value("field"), Some("media_epoch"));

    let stale = Identity { generation: FIRST.generation + 1, ..FIRST };
    let socket = FakeSocket::after_open([Step::Text(event(
        stale,
        OLD_VERSION,
        2,
        "stream.statistics",
        "stale-generation",
        json!({ "statistics": statistics() }),
    ))]);
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;
    let error = failure(&mut events).await;
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("screenStream.identity"));
}

#[tokio::test]
async fn a_typed_daemon_error_keeps_code_retryability_correlation_and_details() {
    let socket = FakeSocket::after_open([text(
        2,
        "stream.error",
        "stream-error-correlation",
        json!({
            "reason": "invalidated",
            "errorCode": "device_changed",
            "errorMessage": "The device restarted.",
            "retryable": true,
            "errorDetails": [{ "key": "reason", "value": "emulator_restarted" }],
        }),
    )]);
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;

    let error = failure(&mut events).await;
    assert_eq!(error.code, TrailClientErrorCode::DeviceChanged);
    assert_eq!(error.correlation_id, "stream-error-correlation");
    assert!(error.retryable);
    assert_eq!(error.details.len(), 1);
    assert_eq!(error.detail_value("reason"), Some("emulator_restarted"));
    assert_eq!(socket.close_count(), 1);
    expect_terminal_close_error(&stream, TrailClientErrorCode::DeviceChanged).await;
    expect_terminal_close_error(&stream, TrailClientErrorCode::DeviceChanged).await;
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn close_is_idempotent_waits_for_the_acknowledgement_and_closes_once() {
    let socket = FakeSocket::with(|_| {});
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;

    stream.close().await.unwrap();
    stream.close().await.unwrap();

    assert_eq!(next_closed(&mut events).await.reason, ScreenStreamCloseReason::ClientRequest);
    assert_eq!(events.next().await.unwrap(), None);
    assert_eq!(socket.close_count(), 1);
    assert_eq!(socket.sent_of("stream.close").len(), 1);
}

#[tokio::test]
async fn media_still_in_flight_when_the_client_closes_is_dropped() {
    let socket = FakeSocket::with(|socket| {
        socket.media_before_close = vec![media(frame(Configuration, 1)), media(frame(Keyframe, 2)), media(frame(Delta, 3))];
    });
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next_opened(&mut events).await;

    stream.close().await.unwrap();

    assert_eq!(next_closed(&mut events).await.reason, ScreenStreamCloseReason::ClientRequest);
    assert_eq!(events.next().await.unwrap(), None);
}

#[tokio::test]
async fn a_keyframe_request_is_correlated_on_the_same_connection() {
    let socket = FakeSocket::after_open([media(frame(Configuration, 1)), media(frame(Keyframe, 2))]);
    let stream = open_socket(&socket).await;
    stream.request_keyframe().await.unwrap();
    let mut events = stream.events();
    for _ in 0..3 {
        next(&mut events).await;
    }
    assert!(matches!(next(&mut events).await, ScreenStreamEvent::Ready(_)));

    stream.close().await.unwrap();

    assert_eq!(socket.sent_of("stream.requestKeyframe").len(), 1);
    assert_eq!(socket.sent_of("stream.close").len(), 1);
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn ping_and_pong_are_correlated_on_the_same_connection() {
    let socket = FakeSocket::with(|_| {});
    let stream = open_socket(&socket).await;
    stream.ping().await.unwrap();
    stream.close().await.unwrap();

    let mut events = stream.events();
    next_opened(&mut events).await;
    assert_eq!(next_closed(&mut events).await.reason, ScreenStreamCloseReason::ClientRequest);
    assert_eq!(events.next().await.unwrap(), None);
    assert_eq!(socket.sent_of("ping").len(), 1);
    assert_eq!(socket.sent_of("stream.close").len(), 1);
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn cancelling_a_suspended_consumer_closes_its_socket_exactly_once() {
    let socket = FakeSocket::with(|_| {});
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;

    let receive = tokio::spawn(async move { events.next().await });
    socket.wait_until_receive_count(2).await;
    receive.abort();
    assert!(receive.await.unwrap_err().is_cancelled());

    socket.wait_until_closed().await;
    expect_terminal_close_error(&stream, TrailClientErrorCode::Cancelled).await;
    expect_terminal_close_error(&stream, TrailClientErrorCode::Cancelled).await;
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn a_second_consumer_is_rejected_without_disturbing_the_owner() {
    let socket = FakeSocket::with(|_| {});
    let stream = open_socket(&socket).await;
    let mut owner = stream.events();
    let mut second = stream.events();
    next(&mut owner).await;

    assert_eq!(failure(&mut second).await.code, TrailClientErrorCode::InvalidArgument);

    stream.close().await.unwrap();
    assert_eq!(socket.close_count(), 1);
}

fn pre_open_error(fields: serde_json::Value) -> (&'static str, serde_json::Value) {
    let mut error = json!({
        "errorCode": "device_not_ready",
        "errorMessage": "The device is not ready.",
        "retryable": true,
    });
    error.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    ("stream.error", error)
}

fn admitted_error(fields: serde_json::Value) -> (&'static str, serde_json::Value) {
    let mut error = json!({
        "reason": "invalidated",
        "errorCode": "device_changed",
        "errorMessage": "The admitted stream failed.",
        "retryable": true,
    });
    error.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    ("stream.error", error)
}

async fn open_failure(response: (&'static str, serde_json::Value)) -> TrailClientError {
    let socket = FakeSocket::with(|socket| socket.open_response = response);
    let error = open_stream(&FakeFactory::sockets([&socket])).await.expect_err("the open must fail");
    assert_eq!(socket.close_count(), 1);
    error
}

#[tokio::test]
async fn pre_open_and_admitted_errors_use_their_exact_shapes() {
    let error = open_failure(pre_open_error(json!({}))).await;
    assert_eq!((error.code, error.retryable), (TrailClientErrorCode::DeviceNotReady, true));

    let error = open_failure(admitted_error(json!({}))).await;
    assert_eq!((error.code, error.retryable), (TrailClientErrorCode::DeviceChanged, true));
}

#[tokio::test]
async fn unknown_fields_are_rejected_in_every_opening_shape() {
    let unknown = json!({ "future": true });
    for response in [
        ("stream.opened", unknown.clone()),
        pre_open_error(unknown.clone()),
        admitted_error(unknown.clone()),
    ] {
        assert_eq!(open_failure(response).await.code, TrailClientErrorCode::ProtocolMismatch);
    }
}

#[tokio::test]
async fn the_active_phase_rejects_pre_open_errors_and_incoherent_identity_or_reason() {
    let late_pre_open = text(
        2,
        "stream.error",
        "late-pre-open",
        json!({ "errorCode": "device_not_ready", "errorMessage": "not ready", "retryable": true }),
    );
    expect_active_protocol_mismatch(FakeSocket::after_open([late_pre_open])).await;

    let changed = |reason: &str| {
        json!({ "reason": reason, "errorCode": "device_changed", "errorMessage": "changed", "retryable": true })
    };
    let drifted = Identity { session_id: "another-session", ..FIRST };
    let drift = event(drifted, OLD_VERSION, 2, "stream.error", "identity-drift", changed("invalidated"));
    expect_active_protocol_mismatch(FakeSocket::after_open([Step::Text(drift)])).await;

    let incoherent = text(2, "stream.error", "bad-reason", changed("cancelled"));
    expect_active_protocol_mismatch(FakeSocket::after_open([incoherent])).await;
}

#[tokio::test]
async fn unsupported_media_profiles_are_rejected() {
    for codec in ["h264", "hevc"] {
        let response = ("stream.opened", json!({ "codec": codec, "format": "annexb" }));
        assert_eq!(open_failure(response).await.code, TrailClientErrorCode::ProtocolMismatch);
    }
}

async fn open_current(socket: &Arc<FakeSocket>) -> (ScreenStream, Arc<FakeFactory>) {
    let factory = FakeFactory::sockets([socket]);
    let stream = open_with(&factory, Arc::default(), DEVICE_ID, CURRENT).await.unwrap();
    (stream, factory)
}

#[tokio::test]
async fn the_stream_confirms_ordered_pointer_phases_and_atomic_commands() {
    let socket = FakeSocket::with(|socket| socket.version = CURRENT);
    let (stream, factory) = open_current(&socket).await;
    let consumer = drain(&stream);

    for (sequence, phase) in [(1, ScreenPointerPhase::Began), (2, ScreenPointerPhase::Ended)] {
        let event = ScreenPointerEvent::new("gesture-1", sequence, phase, point(0.25, 0.75)).unwrap();
        stream.send_pointer(event).await.unwrap();
    }
    for command in [ScreenStreamCommand::Home, ScreenStreamCommand::AppSwitcher, ScreenStreamCommand::Shake] {
        stream.send_command(command).await.unwrap();
    }
    stream.close().await.unwrap();
    consumer.await.unwrap().unwrap();

    let controls = socket.sent().split_off(1);
    let kinds: Vec<_> = controls.iter().map(|control| control["type"].as_str().unwrap()).collect();
    assert_eq!(
        kinds,
        ["stream.pointer", "stream.pointer", "stream.command", "stream.command", "stream.command", "stream.close"]
    );
    assert_eq!(controls[0]["gestureSequence"], 1);
    assert_eq!(controls[0]["contacts"][0]["phase"], "began");
    assert_eq!(controls[1]["gestureSequence"], 2);
    assert_eq!(controls[1]["contacts"][0]["phase"], "ended");
    assert_eq!(controls[2]["command"], "home");
    assert_eq!(controls[3]["command"], "appSwitcher");
    assert_eq!(controls[4]["command"], "shake");
    assert_eq!(factory.requested_versions(), [CURRENT]);
}

#[test]
fn a_pointer_frame_travels_as_one_contact_per_finger_with_its_id_and_phase() {
    let (began, ended, moved) = (ScreenPointerPhase::Began, ScreenPointerPhase::Ended, ScreenPointerPhase::Moved);

    let (first, second) = (point(0.4, 0.5), point(0.6, 0.5));
    let pair = ScreenPointerEvent::with_points("g", 1, began, vec![first.clone(), second.clone()]).unwrap();
    let wire = super::super::screen_stream_mapping::wire_screen_stream_pointer("r1", &pair).unwrap();
    assert_eq!(wire.contacts.iter().map(|c| c.id).collect::<Vec<_>>(), [0, 1]);
    assert_eq!(wire.contacts.iter().map(|c| c.point.x).collect::<Vec<_>>(), [0.4, 0.6]);
    assert!(wire.contacts.iter().all(|c| c.phase == began));

    // A finger enters in the middle of the gesture and another lifts while the first goes on.
    let mixed = ScreenPointerEvent::with_contacts(
        "g",
        2,
        vec![contact(0, moved, 0.4, 0.5), contact(1, ended, 0.6, 0.5), contact(2, began, 0.6, 0.5)],
    )
    .unwrap();
    let wire = super::super::screen_stream_mapping::wire_screen_stream_pointer("r2", &mixed).unwrap();
    assert_eq!(wire.contacts.iter().map(|c| c.id).collect::<Vec<_>>(), [0, 1, 2]);
    assert_eq!(wire.contacts.iter().map(|c| c.phase.as_str()).collect::<Vec<_>>(), ["moved", "ended", "began"]);
    assert_eq!(mixed.phase(), moved);
    assert!(!mixed.is_final());

    let single = ScreenPointerEvent::new("g", 1, began, first.clone()).unwrap();
    assert_eq!(single.contacts.len(), 1);
    assert_eq!(single.points(), [first.clone()]);
    assert!(ScreenPointerEvent::with_points("g", 1, began, Vec::new()).is_err());
    assert!(ScreenPointerEvent::with_points("g", 1, began, vec![first; 6]).is_err());
    // A frame never repeats a finger id.
    let repeated = vec![contact(3, began, 0.4, 0.5), contact(3, began, 0.6, 0.5)];
    assert!(ScreenPointerEvent::with_contacts("g", 1, repeated).is_err());
}

#[tokio::test]
async fn a_pointer_rejection_keeps_the_reason_the_mirror_reads() {
    let reason = "ios_simulator_voiceover_touch_unsupported";
    let socket = FakeSocket::with(|socket| {
        socket.pointer_rejection = Some(json!({
            "errorCode": "input_unsupported",
            "errorMessage": "Touch gestures with VoiceOver require iOS 27.",
            "retryable": false,
            "errorDetails": [{ "key": "reason", "value": reason }],
        }));
    });
    let stream = open_socket(&socket).await;
    let consumer = drain(&stream);

    let event = ScreenPointerEvent::new("gesture", 1, ScreenPointerPhase::Began, point(0.5, 0.5)).unwrap();
    let rejection = stream.send_pointer(event).await.unwrap_err();
    stream.close().await.unwrap();
    consumer.await.unwrap().unwrap();

    assert_eq!(rejection.code, TrailClientErrorCode::InputUnsupported);
    assert_eq!(rejection.details.len(), 1);
    assert_eq!(rejection.detail_value("reason"), Some(reason));
    assert!(rejection.guidance(&Surface::CLI).unwrap().ends_with("retry this command."));
    assert!(rejection.guidance(&Surface::MCP).unwrap().ends_with("retry this tool."));
}

#[tokio::test]
async fn the_stream_drives_a_foldable_hinge_and_orientation() {
    let socket = FakeSocket::with(|socket| socket.version = CURRENT);
    let (stream, factory) = open_current(&socket).await;
    let consumer = drain(&stream);

    stream.send_command(ScreenStreamCommand::Hinge { degrees: 128.5 }).await.unwrap();
    let landscape = trail_api::DevicePhysicalOrientation::LandscapeLeft;
    stream.send_command(ScreenStreamCommand::Orientation(landscape)).await.unwrap();
    let error = stream.send_command(ScreenStreamCommand::Hinge { degrees: 181.0 }).await.unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
    stream.close().await.unwrap();
    consumer.await.unwrap().unwrap();

    let commands = socket.sent_of("stream.command");
    assert_eq!(commands.iter().map(|c| c["command"].as_str().unwrap()).collect::<Vec<_>>(), ["hinge", "orientation"]);
    assert_eq!(commands[0]["degrees"], 128.5);
    assert_eq!(commands[0].get("orientation"), None);
    assert_eq!(commands[1]["orientation"], "landscapeLeft");
    assert_eq!(commands[1].get("degrees"), None);
    assert_eq!(factory.requested_versions(), [CURRENT]);
}

#[tokio::test]
async fn the_stream_surfaces_touches_of_others_and_a_pointer_without_contacts_fails_closed() {
    let swipe = json!({
        "touchId": "00000000-0000-0000-0000-000000000001",
        "kind": "swipe",
        "driver": "agent",
        "points": [{ "x": 0.5, "y": 0.9, "ms": 0 }, { "x": 0.5, "y": 0.1, "ms": 300 }],
        "durationMs": 300,
        "author": { "kind": "cli", "instanceId": "cli-claude-s1", "name": "Claude Code" },
    });
    let pointer = json!({
        "touchId": "g1",
        "kind": "pointer",
        "driver": "human",
        "points": [],
        "contacts": [
            { "id": 0, "phase": "ended", "point": { "x": 0.25, "y": 0.5 } },
            { "id": 1, "phase": "moved", "point": { "x": 0.75, "y": 0.5 } },
        ],
    });
    let socket = FakeSocket::with(|socket| {
        socket.version = CURRENT;
        socket.after_open = vec![
            Step::Text(event(FIRST, CURRENT, 2, "stream.touch", "open", swipe)),
            Step::Text(event(FIRST, CURRENT, 3, "stream.touch", "open", pointer)),
        ];
    });
    // A daemon advertising the current protocol must get a stream in the touch profile, or it
    // never sends `stream.touch`.
    let (stream, factory) = open_current(&socket).await;
    assert_eq!(factory.requested_versions(), [CURRENT]);
    let mut events = stream.events();
    next_opened(&mut events).await;
    let ScreenStreamEvent::Touch(first) = next(&mut events).await else { panic!("expected a touch") };
    let ScreenStreamEvent::Touch(second) = next(&mut events).await else { panic!("expected a touch") };

    assert_eq!(
        first,
        ScreenTouch {
            touch_id: "00000000-0000-0000-0000-000000000001".to_owned(),
            kind: trail_api::ScreenStreamTouchKind::Swipe,
            driver: trail_api::ScreenStreamTouchDriver::Agent,
            points: vec![
                trail_api::ScreenStreamTouchPoint { x: 0.5, y: 0.9, ms: 0 },
                trail_api::ScreenStreamTouchPoint { x: 0.5, y: 0.1, ms: 300 },
            ],
            duration_milliseconds: Some(300),
            contacts: Vec::new(),
            author: Some(trail_api::ClientAuthor {
                kind: trail_api::ClientKind::Cli,
                instance_id: "cli-claude-s1".to_owned(),
                name: Some("Claude Code".to_owned()),
            }),
        }
    );
    assert_eq!(
        second,
        ScreenTouch {
            touch_id: "g1".to_owned(),
            kind: trail_api::ScreenStreamTouchKind::Pointer,
            driver: trail_api::ScreenStreamTouchDriver::Human,
            points: Vec::new(),
            duration_milliseconds: None,
            // Two fingers: the first lifts in this frame while the second keeps moving.
            contacts: vec![
                contact(0, ScreenPointerPhase::Ended, 0.25, 0.5),
                contact(1, ScreenPointerPhase::Moved, 0.75, 0.5),
            ],
            author: None,
        }
    );
    stream.close().await.unwrap();

    let phaseless = text(
        2,
        "stream.touch",
        "open",
        json!({ "touchId": "g2", "kind": "pointer", "driver": "human", "points": [] }),
    );
    let invalid = open_socket(&FakeSocket::after_open([phaseless])).await;
    let mut events = invalid.events();
    next(&mut events).await;
    failure(&mut events).await;
}

#[tokio::test]
async fn the_companion_panel_chunks_are_their_own_events() {
    let mut companion = frame(Configuration, 1);
    companion[7] = 0x01;
    let socket = FakeSocket::with(|socket| {
        socket.version = CURRENT;
        socket.after_open = vec![media(companion), media(frame(Configuration, 1)), media(frame(Keyframe, 2))];
    });
    let (stream, factory) = open_current(&socket).await;
    let mut events = stream.events();
    next_opened(&mut events).await;
    let ScreenStreamEvent::Companion(chunk) = next(&mut events).await else { panic!("expected the companion") };
    assert_eq!(chunk.kind, Configuration);
    assert_eq!(next_chunk(&mut events).await.kind, Configuration);
    next_chunk(&mut events).await;
    assert!(matches!(next(&mut events).await, ScreenStreamEvent::Ready(_)));
    assert_eq!(factory.requested_versions(), [CURRENT]);
    stream.close().await.unwrap();
}

fn stamped(mut frame: Vec<u8>, captured_at: u64) -> Vec<u8> {
    frame[24..32].copy_from_slice(&captured_at.to_be_bytes());
    frame
}

#[tokio::test]
async fn a_configuration_and_its_keyframe_may_share_their_source_timestamp() {
    let keyframe = stamped(frame(Keyframe, 2), 1_000);
    let socket = FakeSocket::after_open([media(frame(Configuration, 1)), media(keyframe)]);
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    next(&mut events).await;
    let configuration = next_chunk(&mut events).await;
    let keyframe = next_chunk(&mut events).await;
    let ScreenStreamEvent::Ready(ready) = next(&mut events).await else { panic!("expected ready") };

    assert_eq!((configuration.kind, keyframe.kind), (Configuration, Keyframe));
    assert_eq!(configuration.captured_at_monotonic_nanoseconds, keyframe.captured_at_monotonic_nanoseconds);
    assert_eq!(ready.sequence, keyframe.sequence);
    stream.close().await.unwrap();
}

#[tokio::test]
async fn captured_timestamps_are_strictly_monotonic_within_an_epoch() {
    let socket = FakeSocket::after_open([
        media(frame(Configuration, 1)),
        media(frame(Keyframe, 2)),
        media(stamped(frame(Delta, 3), 2_000)),
    ]);
    let stream = open_socket(&socket).await;
    let mut events = stream.events();
    for _ in 0..4 {
        next(&mut events).await;
    }
    let error = failure(&mut events).await;
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("media_timestamp"));
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn reconnect_keeps_device_session_and_generation_while_allowing_a_new_stream_id() {
    let initial = FakeSocket::after_open([Step::Failure(disconnect())]);
    let drift = FakeSocket::with(|socket| {
        socket.identity = Identity { stream_id: "stream-new", session_id: "session-drift", ..FIRST };
    });
    let stream = open_stream(&FakeFactory::sockets([&initial, &drift])).await.unwrap();
    let mut events = stream.events();
    next(&mut events).await;
    next(&mut events).await;

    let error = failure(&mut events).await;
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("reconnect_identity"));
    assert_eq!(initial.close_count(), 1);
    assert_eq!(drift.close_count(), 1);
}

#[tokio::test]
async fn a_late_receive_from_the_replaced_socket_cannot_cross_the_connection_fence() {
    let old = FakeSocket::with(|socket| {
        socket.control_send_failure = Some(disconnect());
        socket.resumes_receiver_on_close = false;
    });
    let replacement = FakeSocket::with(|socket| socket.identity = SECOND);
    let stream = open_stream(&FakeFactory::sockets([&old, &replacement])).await.unwrap();
    let mut events = stream.events();
    next(&mut events).await;
    let pending = tokio::spawn(async move {
        let event = events.next().await;
        (event, events)
    });
    old.wait_until_receive_count(2).await;

    let error = stream.request_keyframe().await.unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::DaemonUnavailable);
    old.enqueue(text(2, "stream.statistics", "late-old-socket", json!({ "statistics": statistics() })));

    let (event, mut events) = pending.await.unwrap();
    assert!(matches!(event.unwrap(), Some(ScreenStreamEvent::Reconnecting(_))));
    let opened = next_opened(&mut events).await;
    assert_eq!(opened.stream_id, SECOND.stream_id);
    assert_eq!(opened.session_id, FIRST.session_id);
    assert_eq!(opened.generation, FIRST.generation);
    stream.close().await.unwrap();
    assert_eq!(old.close_count(), 1);
    assert_eq!(replacement.close_count(), 1);
}

#[tokio::test]
async fn pending_controls_are_bounded_at_two_and_close_still_cleans_up_once() {
    let socket = FakeSocket::with(|socket| socket.acknowledge_controls = false);
    let stream = open_socket(&socket).await;
    stream.request_keyframe().await.unwrap();
    stream.ping().await.unwrap();
    let error = stream.request_keyframe().await.unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
    stream.close().await.unwrap();
    stream.close().await.unwrap();
    assert_eq!(socket.close_count(), 1);
    assert_eq!(socket.sent_of("stream.close").len(), 1);
}

#[tokio::test]
async fn statistics_histograms_require_exactly_fifteen_cumulative_buckets() {
    let mut statistics = statistics();
    statistics["producer"]["captureToEncodeStartNanoseconds"]["cumulativeBucketCounts"] = json!(vec![1; 14]);
    let event = text(2, "stream.statistics", "stats-invalid-histogram", json!({ "statistics": statistics }));
    expect_active_protocol_mismatch(FakeSocket::after_open([event])).await;
}
