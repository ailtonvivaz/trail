//! Where a device plays on the host, over the wire.

use serde_json::json;
use trail_base::TrailErrorCode;

use crate::support::{Daemon, client};

#[tokio::test]
async fn any_client_may_choose_and_a_change_is_one_thing_at_a_time() {
    let daemon = Daemon::new();
    let state = daemon.json("getSoundOutput", &client(json!({}))).await;
    assert_eq!(state["unsupportedReason"], "unavailable");
    assert_eq!(state["output"], "system");
    assert_eq!(state["muteForAgents"], true);

    for choice in
        [json!({ "output": "system", "clientKind": "mcp" }), json!({ "muteForAgents": false, "clientKind": "mcp" })]
    {
        // Allowed: only this device, which no platform plays, cannot change.
        assert_eq!(daemon.refusal("setSoundOutput", &client(choice)).await.code, TrailErrorCode::CapabilityUnavailable);
    }
    let both = client(json!({ "output": "system", "muted": true, "clientKind": "desktop" }));
    assert_eq!(daemon.refusal("setSoundOutput", &both).await.code, TrailErrorCode::InvalidArgument);
}
