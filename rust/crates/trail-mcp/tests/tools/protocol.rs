//! JSON-RPC behavior around a tool call: unknown tools and progress.

use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_mcp::tool_context::ToolContext;
use trail_mcp::{ServerOptions, TrailMcpServer, catalog};

use crate::tools::daemon::{FakeDaemon, Handlers, HangingCall, Server};

#[tokio::test]
async fn an_unknown_tool_is_a_protocol_error_and_bad_arguments_are_a_tool_error() {
    let daemon = FakeDaemon::new(Handlers::default());
    let mut server = Server::start(daemon.clone(), None).await;
    let unknown = server.request("tools/call", json!({ "name": "trail_private_tool", "arguments": {} })).await;
    assert_eq!(unknown["error"]["code"], -32_602);
    assert!(unknown["error"]["message"].as_str().unwrap().contains("Unknown tool"), "{unknown}");

    let invalid = server.call("list_devices", json!({ "token": "must-not-pass" })).await;
    invalid.refusal();
    assert_eq!(invalid.result.get("structuredContent"), None);
    assert_eq!(daemon.invocations(), []);
}

fn wait_call(meta: Option<Value>) -> Value {
    let mut params = json!({
        "name": "wait_for_settled",
        "arguments": { "deviceId": "ios:one", "applicationId": "com.example.app" },
    });
    if let Some(meta) = meta {
        params["_meta"] = meta;
    }
    json!({ "jsonrpc": "2.0", "id": 100, "method": "tools/call", "params": params })
}

#[tokio::test]
async fn a_call_with_a_progress_token_gets_growing_progress_until_it_answers() {
    let daemon =
        FakeDaemon::new(Handlers { hanging_wait: Some(Arc::new(HangingCall::default())), ..Handlers::default() });
    let context = ToolContext::new(daemon.clone(), None);
    let options = ServerOptions { progress_heartbeat: Duration::from_millis(20), ..ServerOptions::default() };
    let served = TrailMcpServer::new(catalog::definitions(context), Some(daemon), options);
    let mut server = Server::serving(served, None).await;

    server.write(wait_call(Some(json!({ "progressToken": "wait-1" })))).await;
    let mut progress = Vec::new();
    for _ in 0..3 {
        let update = server.receive().await;
        assert_eq!(update["method"], "notifications/progress", "{update}");
        assert_eq!(update["params"]["progressToken"], "wait-1");
        assert!(!update["params"]["message"].as_str().unwrap().is_empty());
        progress.push(update["params"]["progress"].as_f64().unwrap());
    }
    assert!(progress.windows(2).all(|pair| pair[0] < pair[1]), "{progress:?}");
}

#[tokio::test]
async fn a_call_without_a_progress_token_gets_only_its_answer() {
    let daemon = FakeDaemon::new(Handlers {
        wait_for_synchronization: Some(Box::new(|_| {
            Err(TrailClientError::new(TrailClientErrorCode::Timeout, "The screen did not settle."))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    server.write(wait_call(None)).await;
    let first = server.receive().await;
    assert_eq!(first["id"], 100, "{first}");
}
