use std::sync::Arc;

use serde_json::json;
use trail_api::ProtocolVersion;
use trail_client_models::{NetworkEventKind, NetworkEventStreamCloseReason, NetworkEventStreamEvent};

use super::{NetworkEventStream, open_with};
use crate::TrailClientErrorCode;
use crate::channel::ChannelMessage;
use crate::channel::fake::{FakeSocket, FakeSocketFactory, endpoint};

const DEVICE: &str = "ios-simulator:network-events";
const TRAFFIC: &str = "traffic-01";
const REQUEST: &str = "request-network-events";
const VERSION: ProtocolVersion = ProtocolVersion { major: 0, minor: 1 };

fn opened() -> ChannelMessage {
    ChannelMessage::Text(
        json!({
            "type": "network.events.opened", "version": {"major": 0, "minor": 1}, "sequence": 1,
            "correlationId": REQUEST, "streamId": "network-stream-01", "deviceId": DEVICE,
            "sessionId": "network-session-01", "generation": 1, "trafficId": TRAFFIC
        })
        .to_string(),
    )
}

fn request(traffic_id: &str) -> ChannelMessage {
    ChannelMessage::Text(
        json!({
            "type": "network.events.event", "version": {"major": 0, "minor": 1}, "sequence": 2,
            "correlationId": "event-01", "streamId": "network-stream-01", "deviceId": DEVICE,
            "trafficId": traffic_id,
            "event": {
                "kind": "request", "flowId": "flow-01", "observedAt": "2026-08-02T12:00:00Z",
                "method": "GET", "url": "https://example.test/api", "headers": {}
            }
        })
        .to_string(),
    )
}

fn closed() -> ChannelMessage {
    ChannelMessage::Text(
        json!({
            "type": "network.events.closed", "version": {"major": 0, "minor": 1}, "sequence": 3,
            "correlationId": "terminal-01", "streamId": "network-stream-01", "deviceId": DEVICE,
            "trafficId": TRAFFIC, "reason": "trafficStopped"
        })
        .to_string(),
    )
}

async fn open(socket: &Arc<FakeSocket>, selector: &str) -> NetworkEventStream {
    let endpoint = endpoint("boot-network-events", VERSION);
    open_with(&endpoint, selector, TRAFFIC, &FakeSocketFactory(socket.clone()), REQUEST).await.unwrap()
}

#[tokio::test]
async fn a_device_selector_resolves_once_and_events_bind_to_the_canonical_identity() {
    let socket = FakeSocket::new(vec![opened(), request(TRAFFIC), closed()]);
    let mut stream = open(&socket, "@started").await;

    assert_eq!(stream.opened.device_id, DEVICE);
    assert!(matches!(stream.events.next().await, Some(Ok(NetworkEventStreamEvent::Event { .. }))));
    assert!(matches!(stream.events.next().await, Some(Ok(NetworkEventStreamEvent::Closed { .. }))));
    assert_eq!(socket.sent()[0]["deviceId"], "@started");
}

#[tokio::test]
async fn open_preserves_identity_and_decodes_traffic_through_terminal_close() {
    let socket = FakeSocket::new(vec![opened(), request(TRAFFIC), closed()]);
    let mut stream = open(&socket, DEVICE).await;

    assert_eq!(stream.opened.device_id, DEVICE);
    assert_eq!(stream.opened.traffic_id, TRAFFIC);
    let Some(Ok(NetworkEventStreamEvent::Event { sequence, network_event })) = stream.events.next().await else {
        panic!("Expected a Network event");
    };
    assert_eq!(sequence, 2);
    assert_eq!(network_event.kind, NetworkEventKind::Request);
    assert_eq!(network_event.flow_id, "flow-01");
    assert_eq!(network_event.method.as_deref(), Some("GET"));
    assert_eq!(
        stream.events.next().await,
        Some(Ok(NetworkEventStreamEvent::Closed {
            sequence: 3,
            reason: NetworkEventStreamCloseReason::TrafficStopped
        }))
    );
    assert!(stream.events.next().await.is_none());

    let sent = socket.sent();
    assert_eq!(sent[0]["type"], "network.events.open");
    assert_eq!(sent[0]["deviceId"], DEVICE);
    assert_eq!(sent[0]["trafficId"], TRAFFIC);
    assert_eq!(sent[0]["clientKind"], "test");
    assert_eq!(sent[0]["clientInstanceId"], "network-events-client");
}

#[tokio::test]
async fn explicit_close_sends_one_close_request_and_remains_idempotent() {
    let socket = FakeSocket::new(vec![opened()]);
    let stream = open(&socket, DEVICE).await;

    stream.close().await.unwrap();
    stream.close().await.unwrap();

    let sent = socket.sent();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1]["type"], "network.events.close");
    assert!(!sent[1]["requestId"].as_str().unwrap().is_empty());
    assert_eq!(socket.close_count(), 1);
}

#[tokio::test]
async fn dropping_the_stream_requests_the_close() {
    let socket = FakeSocket::new(vec![opened()]);
    drop(open(&socket, DEVICE).await);

    socket.wait_until_closed().await;

    assert_eq!(socket.sent()[1]["type"], "network.events.close");
}

#[tokio::test]
async fn an_event_for_another_traffic_fails_closed() {
    let socket = FakeSocket::new(vec![opened(), request("traffic-other")]);
    let mut stream = open(&socket, DEVICE).await;

    let error = stream.events.next().await.unwrap().unwrap_err();

    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("field"), Some("streamIdentity"));
    assert_eq!(socket.close_count(), 1);
}
