use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_client_models::LogFollowEvent;

use super::open_device_follow;
use crate::channel::ChannelMessage;
use crate::channel::fake::{FakeSocket, FakeSocketFactory, endpoint};

#[tokio::test]
async fn a_device_selector_resolves_once_to_the_canonical_log_session_identity() {
    let socket = FakeSocket::replying(Vec::new(), |sent, count| {
        if count != 1 {
            return Vec::new();
        }
        let request: Value = serde_json::from_str(sent).unwrap();
        let version = serde_json::to_value(ProtocolVersion::CURRENT).unwrap();
        let opened = json!({
            "version": version, "sequence": 1, "type": "logs.opened",
            "correlationId": request["requestId"],
            "session": {
                "deviceId": "ios-simulator:canonical", "sessionId": "session-log-follow",
                "daemonBootId": "boot-log-follow", "generation": 1, "bootIdentity": "boot-device",
                "state": "ready", "readiness": "ready", "owners": [], "claims": [], "refcount": 1,
                "health": "healthy", "createdMonotonicNanoseconds": 10, "staleReleaseCount": 0
            },
            "scope": "device"
        });
        let closed = json!({
            "version": version, "sequence": 2, "type": "logs.closed",
            "correlationId": request["requestId"], "reason": "sourceEnded"
        });
        vec![ChannelMessage::Text(opened.to_string()), ChannelMessage::Text(closed.to_string())]
    });
    let endpoint = endpoint("boot-log-follow", ProtocolVersion::CURRENT);

    let mut follow =
        open_device_follow(&endpoint, "@started", &FakeSocketFactory(socket.clone())).await.unwrap();

    assert_eq!(follow.opened.session.device_id, "ios-simulator:canonical");
    assert!(matches!(follow.events.next().await, Some(Ok(LogFollowEvent::Closed { .. }))));
    assert!(follow.events.next().await.is_none());
    assert_eq!(socket.sent()[0]["deviceId"], "@started");
    follow.close().await.unwrap();
}
