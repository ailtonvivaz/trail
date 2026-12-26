use trail_runtime::{InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint};

use super::*;
use crate::protocol::*;

fn event(gesture: &str, sequence: u64, phase: InteractivePointerPhase, x: f64, y: f64) -> InteractivePointerEvent {
    let point = NormalizedPoint::new(x, y).expect("point");
    InteractivePointerEvent::new(
        gesture,
        sequence,
        vec![InteractivePointerContact::new(0, phase, point).expect("contact")],
    )
    .expect("event")
}

#[test]
fn encodes_the_pointer_request() {
    let moved = event("gesture-request", 7, InteractivePointerPhase::Moved, 0.25, 0.75);
    let body = Protocol::interactive_pointer_body("pointer-7", &moved).expect("body");
    let envelope: AndroidRunnerEnvelope<AndroidRunnerPointerRequestPayload> =
        serde_json::from_slice(&body).expect("decodes");
    assert_eq!(envelope.version, AndroidRunnerProtocolVersion { major: 0, minor: 2 });
    assert_eq!(envelope.kind, message_type::POINTER_PERFORM);
    assert_eq!(envelope.request_id.as_deref(), Some("pointer-7"));
    assert_eq!(envelope.payload.gesture_id, moved.gesture_id);
    assert_eq!(envelope.payload.sequence, 7);
    assert_eq!(envelope.payload.phase, moved.phase().as_str());
    assert_eq!(envelope.payload.point, AndroidRunnerNormalizedPointPayload { x: 0.25, y: 0.75 });
}

#[test]
fn accepts_only_an_exactly_correlated_acknowledgement() {
    let ended = event("gesture-ack", 2, InteractivePointerPhase::Ended, 0.5, 0.5);
    let response = |sequence: u64| {
        body(
            message_type::POINTER_PERFORMED,
            Some("pointer-2"),
            AndroidRunnerPointerPerformedPayload {
                runner_instance_id: "runner-1".into(),
                gesture_id: ended.gesture_id.clone(),
                sequence,
                phase: ended.phase().as_str().into(),
            },
        )
    };
    let validate = |body: &[u8]| Protocol::validate_interactive_pointer_result(body, "pointer-2", "runner-1", &ended);
    validate(&response(2)).expect("correlated");
    assert_eq!(protocol_error(validate(&response(3))), mismatch("pointer.response"));
}

#[test]
fn rejects_a_sequence_kotlin_cannot_hold() {
    let beyond = event("gesture-overflow", i64::MAX as u64 + 1, InteractivePointerPhase::Began, 0.5, 0.5);
    let error = trail_error(Protocol::interactive_pointer_body("pointer-overflow", &beyond));
    assert_eq!(error.code.as_str(), "invalid_argument");
}
