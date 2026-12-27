//! `probe_stream`.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use serde_json::json;
use trail_client::{ScreenStreamOpened, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_mcp::client::{ScreenStreamHandle, TrailMcpClient};
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session};

const SAMPLE_DEVICE: &str = "ios:sample";

#[derive(Clone)]
struct Handle {
    device_id: String,
    fails_to_close: bool,
    closes: Arc<AtomicUsize>,
}

impl Handle {
    fn new(device_id: &str) -> Self {
        Self { device_id: device_id.into(), fails_to_close: false, closes: Arc::default() }
    }

    fn close_count(&self) -> usize {
        self.closes.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl ScreenStreamHandle for Handle {
    fn opened(&self) -> ScreenStreamOpened {
        ScreenStreamOpened {
            stream_id: "stream-safe".into(),
            device_id: self.device_id.clone(),
            session_id: "session-safe".into(),
            generation: 7,
            reconnected: false,
        }
    }

    async fn close(&self) -> TrailClientResult<()> {
        self.closes.fetch_add(1, Ordering::SeqCst);
        if self.fails_to_close {
            return Err(TrailClientError::new(TrailClientErrorCode::Internal, "close failed"));
        }
        Ok(())
    }
}

struct Client {
    handle: Handle,
    opened: Log<String>,
}

fn client(handle: &Handle) -> Arc<Client> {
    Arc::new(Client { handle: handle.clone(), opened: Log::default() })
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn open_screen_stream_probe(&self, device_id: &str) -> TrailClientResult<Box<dyn ScreenStreamHandle>> {
        self.opened.push(device_id.into());
        Ok(Box::new(self.handle.clone()))
    }
}

#[test]
fn publishes_a_finite_closed_world_stream_probe_schema() {
    let published = tool("probe_stream");
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);

    assert_eq!(published.input_schema["$schema"], DIALECT);
    assert_eq!(published.input_schema["additionalProperties"], false);

    let output = published.output_schema.unwrap();
    assert_eq!(output["additionalProperties"], false);
    assert_eq!(output["required"], json!(["streamId", "deviceId", "sessionId", "generation", "reconnected"]));
}

#[tokio::test]
async fn opens_copies_public_identity_and_closes_exactly_once() {
    let handle = Handle::new(SAMPLE_DEVICE);
    let client = client(&handle);
    let mut session = Session::start(client.clone(), None).await;

    // The session also holds the answer to the closed output schema.
    let result = session.call("probe_stream", json!({})).await;

    assert_eq!(
        result.output(),
        &json!({
            "streamId": "stream-safe",
            "deviceId": SAMPLE_DEVICE,
            "sessionId": "session-safe",
            "generation": 7,
            "reconnected": false,
        })
    );
    assert_eq!(handle.close_count(), 1);
    assert_eq!(client.opened.entries(), ["@started"]);

    let text = result.result.to_string().to_lowercase();
    for word in ["h264", "keyframe", "chunk", "payload"] {
        assert!(!text.contains(word), "{word}");
    }
}

#[tokio::test]
async fn an_explicit_device_overrides_the_environment() {
    let handle = Handle::new("ios:explicit");
    let client = client(&handle);
    let mut session = Session::start(client.clone(), Some("ios:environment")).await;

    session.call("probe_stream", json!({ "deviceId": "ios:explicit" })).await.output();

    assert_eq!(client.opened.entries(), ["ios:explicit"]);
    assert_eq!(handle.close_count(), 1);
}

#[tokio::test]
async fn a_close_failure_is_attempted_once_and_becomes_the_operation_error() {
    let handle = Handle { fails_to_close: true, ..Handle::new(SAMPLE_DEVICE) };
    let mut session = Session::start(client(&handle), None).await;

    let result = session.call("probe_stream", json!({})).await;

    assert_eq!(result.error()["code"], "internal");
    assert_eq!(handle.close_count(), 1);
}

#[tokio::test]
async fn rejects_unknown_arguments_before_opening_a_stream() {
    let client = client(&Handle::new(SAMPLE_DEVICE));
    let mut session = Session::start(client.clone(), None).await;

    let result = session.call("probe_stream", json!({ "token": "secret" })).await;

    assert_eq!(result.refusal(), "Unknown argument: token.");
    assert_eq!(client.opened.entries(), Vec::<String>::new());
}
