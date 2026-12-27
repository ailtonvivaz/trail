//! `get_clipboard` and `set_clipboard`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::{ClipboardReadResult, ClipboardWriteResult};
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session, branches, operations, property_names, response_metadata, set};

const DEVICE: &str = "ios-simulator:clipboard";
const TEXT: &str = "Trail clipboard \u{1F463}";
const TOOLS: [&str; 2] = ["get_clipboard", "set_clipboard"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Read(String),
    Write(String, String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn read_result() -> ClipboardReadResult {
    ClipboardReadResult {
        device_id: DEVICE.into(),
        session_id: "session-clipboard".into(),
        generation: 5,
        text: TEXT.into(),
        metadata: response_metadata("clipboard-correlation"),
    }
}

fn write_result() -> ClipboardWriteResult {
    ClipboardWriteResult {
        device_id: DEVICE.into(),
        session_id: "session-clipboard".into(),
        generation: 5,
        byte_count: TEXT.len() as i64,
        metadata: response_metadata("clipboard-correlation"),
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn read_clipboard(&self, device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        self.log.push(Invocation::Read(device_id.into()));
        Ok(read_result())
    }

    async fn write_clipboard(&self, device_id: &str, text: &str) -> TrailClientResult<ClipboardWriteResult> {
        self.log.push(Invocation::Write(device_id.into(), text.into()));
        Ok(write_result())
    }
}

fn cases() -> [(Value, Invocation, Value); 2] {
    [
        (
            json!({ "operation": "read", "deviceId": DEVICE }),
            Invocation::Read(DEVICE.into()),
            serde_json::to_value(read_result()).unwrap(),
        ),
        (
            json!({ "operation": "write", "deviceId": DEVICE, "text": TEXT }),
            Invocation::Write(DEVICE.into(), TEXT.into()),
            serde_json::to_value(write_result()).unwrap(),
        ),
    ]
}

#[tokio::test]
async fn dispatches_each_clipboard_operation_exactly_once() {
    for (arguments, invocation, expected) in cases() {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), Some("ios-simulator:environment")).await;
        // The session also holds every answer to the tool's closed output schema.
        let result = session.routed(&TOOLS, arguments).await;
        assert_eq!(result.output(), &expected);
        assert_eq!(client.log.entries(), [invocation]);
    }
}

#[tokio::test]
async fn rejects_invalid_clipboard_shapes_before_dispatch() {
    let invalid = [
        json!({ "operation": "clear" }),
        json!({ "operation": "read", "authToken": "must-not-pass" }),
        json!({ "operation": "read", "text": "must-not-pass" }),
        json!({ "operation": "write" }),
        json!({ "operation": "write", "text": 42 }),
    ];
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in invalid {
        session.routed(&TOOLS, arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn advertises_closed_inputs_exact_outputs_and_conservative_annotations() {
    let published = TOOLS.map(tool);
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 2);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    let words: Vec<String> = inputs.iter().flat_map(|input| operations(input, "operation")).collect();
    assert_eq!(words, ["read", "write"]);
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));

    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    assert!(outputs.iter().all(|output| output["additionalProperties"] == false));
    let properties: Vec<_> = outputs
        .iter()
        .map(|output| {
            let mut names = property_names(output);
            // Every published tool also says what the person decided.
            names.remove("userDecision");
            names
        })
        .collect();
    assert_eq!(
        properties,
        [
            set(["deviceID", "sessionID", "generation", "metadata", "text"]),
            set(["deviceID", "sessionID", "generation", "metadata", "byteCount"]),
        ]
    );
}
