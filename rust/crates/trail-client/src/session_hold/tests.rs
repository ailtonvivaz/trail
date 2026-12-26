use std::sync::Arc;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_client_models::{SessionHoldEvent, SessionHoldReleaseReason};

use super::{SessionHold, open_with};
use crate::channel::ChannelMessage;
use crate::channel::fake::{FakeSocket, FakeSocketFactory, endpoint};
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const SESSION: &str = "session-hold-test";
const ACQUIRE: &str = "request-hold-test";

fn version() -> Value {
    serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
}

fn text(value: Value) -> ChannelMessage {
    ChannelMessage::Text(value.to_string())
}

fn acquired() -> ChannelMessage {
    text(json!({
        "version": version(), "sequence": 1, "type": "session.acquired", "correlationId": ACQUIRE,
        "session": {
            "deviceId": DEVICE, "sessionId": SESSION, "daemonBootId": "daemon-hold-test",
            "generation": 1, "bootIdentity": "boot-hold-test", "state": "ready", "readiness": "ready",
            "owners": [], "claims": [], "refcount": 1, "health": "healthy",
            "createdMonotonicNanoseconds": 10, "staleReleaseCount": 0
        }
    }))
}

fn released(sequence: i64, session_id: &str, correlation_id: &str) -> ChannelMessage {
    text(json!({
        "version": version(), "sequence": sequence, "type": "session.released",
        "correlationId": correlation_id, "deviceId": DEVICE, "sessionId": session_id,
        "reason": "clientRequest"
    }))
}

/// Answers `session.release` with a released event for `correlation_id`, or for the request itself.
fn answering(correlation_id: Option<&'static str>) -> Arc<FakeSocket> {
    FakeSocket::replying(vec![acquired()], move |sent, _| {
        let sent: Value = serde_json::from_str(sent).unwrap();
        if sent["type"] != "session.release" {
            return Vec::new();
        }
        let request_id = sent["requestId"].as_str().unwrap();
        vec![released(2, SESSION, correlation_id.unwrap_or(request_id))]
    })
}

async fn open(socket: &Arc<FakeSocket>, selector: &str) -> TrailClientResult<SessionHold> {
    let endpoint = endpoint("daemon-hold-test", ProtocolVersion::CURRENT);
    open_with(&endpoint, selector, &FakeSocketFactory(socket.clone()), ACQUIRE).await
}

async fn second_event_failure(hold: &mut SessionHold) -> TrailClientError {
    assert!(hold.events.next().await.unwrap().is_ok());
    hold.events.next().await.unwrap().unwrap_err()
}

#[tokio::test]
async fn acquire_and_terminal_release_events_preserve_sequence_and_identity() {
    let socket = FakeSocket::new(vec![acquired(), released(2, SESSION, "corr-released")]);
    let mut hold = open(&socket, DEVICE).await.unwrap();

    let mut events = Vec::new();
    while let Some(event) = hold.events.next().await {
        events.push(event.unwrap());
    }

    assert_eq!(events.len(), 2);
    let SessionHoldEvent::Acquired { sequence, session, .. } = &events[0] else {
        panic!("Expected session.acquired as the first event");
    };
    assert_eq!((*sequence, session.device_id.as_str()), (1, DEVICE));
    assert_eq!(
        events[1],
        SessionHoldEvent::Released {
            sequence: 2,
            correlation_id: "corr-released".to_owned(),
            device_id: DEVICE.to_owned(),
            session_id: SESSION.to_owned(),
            reason: SessionHoldReleaseReason::ClientRequest,
        }
    );
    assert!(socket.is_closed());
    let acquire = &socket.sent()[0];
    assert_eq!(acquire["type"], "session.acquire");
    assert_eq!(acquire["deviceId"], DEVICE);
    assert_eq!(acquire["clientKind"], "cli");
    assert_eq!(acquire["clientInstanceId"], "cli-hold-test");

    // The terminal result is cached, so explicit cleanup remains idempotent.
    hold.release().await.unwrap();
}

#[tokio::test]
async fn a_human_device_selector_resolves_to_the_canonical_session_identity() {
    let socket = answering(None);
    let hold = open(&socket, "7219").await.unwrap();

    assert_eq!(hold.acquired_session.device_id, DEVICE);
    assert_eq!(socket.sent()[0]["deviceId"], "7219");
    hold.release().await.unwrap();
}

#[tokio::test]
async fn explicit_release_sends_session_release_and_waits_for_its_terminal_event() {
    let socket = answering(None);
    let hold = open(&socket, DEVICE).await.unwrap();

    hold.release().await.unwrap();

    let sent = socket.sent();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1]["type"], "session.release");
    assert!(!sent[1]["requestId"].as_str().unwrap().is_empty());
    assert!(socket.is_closed());
}

#[tokio::test]
async fn an_out_of_order_terminal_event_fails_closed() {
    let socket = FakeSocket::new(vec![acquired(), released(3, SESSION, "corr-released")]);
    let mut hold = open(&socket, DEVICE).await.unwrap();

    let error = second_event_failure(&mut hold).await;

    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("sequence"));
    assert!(socket.is_closed());
}

#[tokio::test]
async fn a_terminal_event_for_another_session_fails_closed() {
    let socket = FakeSocket::new(vec![acquired(), released(2, "session-other", "corr-released")]);
    let mut hold = open(&socket, DEVICE).await.unwrap();

    let error = second_event_failure(&mut hold).await;

    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("released_session_id"));
    assert!(socket.is_closed());
}

#[tokio::test]
async fn the_release_response_must_correlate_to_the_release_request() {
    let socket = answering(Some("stale-release-request"));
    let hold = open(&socket, DEVICE).await.unwrap();

    let error = hold.release().await.unwrap_err();

    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("released_correlation_id"));
    assert!(socket.is_closed());
}

#[tokio::test]
async fn cancelling_release_closes_the_connection_and_finishes_the_waiters() {
    let socket = FakeSocket::new(vec![acquired()]);
    let mut hold = open(&socket, DEVICE).await.unwrap();
    let releaser = hold.releaser();
    let release = tokio::spawn(async move { releaser.release().await });

    socket.wait_until_sent(2).await;
    release.abort();
    assert!(release.await.unwrap_err().is_cancelled());

    assert_eq!(second_event_failure(&mut hold).await.code, TrailClientErrorCode::Cancelled);
    assert_eq!(hold.release().await.unwrap_err().code, TrailClientErrorCode::Cancelled);
    assert!(socket.is_closed());
}

#[tokio::test]
async fn the_first_error_frame_is_versioned_sequenced_and_surfaced() {
    let socket = FakeSocket::new(vec![text(json!({
        "version": version(), "sequence": 1, "type": "error", "correlationId": "corr-error",
        "error": {
            "code": "unauthenticated", "message": "The hold failed.", "retryable": false,
            "correlationId": "corr-error", "details": [], "causes": []
        }
    }))]);

    let error = open(&socket, DEVICE).await.err().unwrap();

    assert_eq!(error.code, TrailClientErrorCode::Unauthenticated);
    assert_eq!(error.correlation_id, "corr-error");
    assert!(socket.is_closed());
}

#[tokio::test]
async fn binary_frames_are_rejected() {
    let socket = FakeSocket::new(vec![ChannelMessage::Binary(vec![1])]);

    let error = open(&socket, DEVICE).await.err().unwrap();

    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert!(socket.is_closed());
}
