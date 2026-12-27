//! The server over an in-memory stdio.

use crate::support;

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Map, Value, json};
use support::{FakeClient, devices};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_mcp::result::{self, CallToolResult, ToolFailure};
use trail_mcp::{ServerOptions, ToolDefinition, ToolHandler, TrailMcpServer, TrailMcpToolSelection, catalog};

type Script = dyn Fn(&str, &Map<String, Value>) -> Result<CallToolResult, ToolFailure> + Send + Sync;

/// A handler of the test: records what it was called with and answers as scripted.
struct Scripted {
    name: String,
    calls: Arc<Mutex<Vec<Map<String, Value>>>>,
    script: Arc<Script>,
}

#[async_trait]
impl ToolHandler for Scripted {
    async fn call(&self, arguments: Map<String, Value>) -> Result<CallToolResult, ToolFailure> {
        if self.name == "list_devices" && arguments.contains_key("hang") {
            std::future::pending::<()>().await;
        }
        self.calls.lock().unwrap().push(arguments.clone());
        (self.script)(&self.name, &arguments)
    }
}

fn definitions(calls: &Arc<Mutex<Vec<Map<String, Value>>>>, script: Arc<Script>) -> Vec<ToolDefinition> {
    catalog::current()
        .into_iter()
        .map(|tool| ToolDefinition {
            handler: Arc::new(Scripted { name: tool.name.clone(), calls: calls.clone(), script: script.clone() }),
            tool,
        })
        .collect()
}

fn succeeding() -> Arc<Script> {
    Arc::new(|_, _| result::success("Done.", json!({ "ok": true }), Vec::new()))
}

struct Connection {
    input: WriteHalf<DuplexStream>,
    output: Lines<BufReader<ReadHalf<DuplexStream>>>,
}

impl Connection {
    fn open(server: TrailMcpServer) -> Self {
        let (client, served) = tokio::io::duplex(4 * 1024 * 1024);
        let (read, write) = tokio::io::split(served);
        tokio::spawn(server.serve(BufReader::new(read), write));
        let (output, input) = tokio::io::split(client);
        Self { input, output: BufReader::new(output).lines() }
    }

    async fn send(&mut self, message: Value) {
        self.write(&message.to_string()).await;
    }

    async fn write(&mut self, line: &str) {
        self.input.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    }

    async fn receive(&mut self) -> Value {
        let line = self.output.next_line().await.unwrap().expect("the server is writing");
        serde_json::from_str(&line).unwrap()
    }

    async fn call(&mut self, id: u64, method: &str, params: Value) -> Value {
        self.send(json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })).await;
        self.receive().await
    }

    async fn initialize(&mut self, capabilities: Value) -> Value {
        self.call(
            1,
            "initialize",
            json!({
                "protocolVersion": "2025-06-18",
                "capabilities": capabilities,
                "clientInfo": { "name": "test", "version": "1" },
            }),
        )
        .await
    }
}

/// The arguments each call arrived with.
type Calls = Arc<Mutex<Vec<Map<String, Value>>>>;

fn following(selection: &[&str], client: FakeClient, script: Arc<Script>) -> (Connection, Calls) {
    let calls = Arc::new(Mutex::new(Vec::new()));
    let names: Vec<String> = selection.iter().map(|name| (*name).to_owned()).collect();
    let server = TrailMcpServer::following(
        definitions(&calls, script),
        TrailMcpToolSelection::from_names(&names, Vec::new()).unwrap(),
        Arc::new(client),
        ServerOptions::default(),
    );
    (Connection::open(server), calls)
}

fn all() -> (Connection, Calls) {
    following(&["all"], FakeClient::default(), succeeding())
}

/// The golden texts are the Mac's; another host has its own name in them.
fn as_recorded(actual: &Value) -> Value {
    serde_json::from_str(&actual.to_string().replace(trail_base::THIS_HOST, "this Mac")).unwrap()
}

#[tokio::test]
async fn answers_the_handshake_and_listings_as_recorded() {
    let golden: Value = serde_json::from_str(include_str!("golden/mcp-all.json")).unwrap();
    let (mut connection, _) = all();
    let initialize = connection.initialize(json!({})).await;
    assert_eq!(initialize, golden[0]);
    for (index, method) in
        [(1, "tools/list"), (2, "resources/list"), (3, "resources/templates/list"), (4, "prompts/list")]
    {
        let id = golden[index]["id"].as_u64().unwrap();
        assert_eq!(as_recorded(&connection.call(id, method, json!({})).await), golden[index], "{method}");
    }
}

#[tokio::test]
async fn lists_the_default_toolsets_as_recorded() {
    let golden: Value = serde_json::from_str(include_str!("golden/mcp-default.json")).unwrap();
    let (mut connection, _) = following(&[], FakeClient::default(), succeeding());
    assert_eq!(connection.initialize(json!({})).await, golden[0]);
    assert_eq!(as_recorded(&connection.call(2, "tools/list", json!({})).await), golden[1]);
}

#[tokio::test]
async fn refuses_requests_before_initialize_and_keeps_those_after_it_in_a_burst() {
    let (mut connection, _) = all();
    let early = connection.call(7, "tools/list", json!({})).await;
    assert_eq!(early["error"]["message"], "Invalid Request: Server is not initialized");
    assert_eq!(connection.call(8, "ping", json!({})).await["result"], json!({}));

    // A client may write `initialize` and its next requests at once.
    let burst = [
        json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": { "capabilities": { "experimental": { "codex/auth-change": {} } } } }),
        json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }),
        json!({ "jsonrpc": "2.0", "id": 2, "method": "resources/list" }),
    ]
    .map(|message| message.to_string())
    .join("\n");
    connection.write(&burst).await;
    assert_eq!(connection.receive().await["result"]["protocolVersion"], "2025-11-25");
    assert!(connection.receive().await["result"]["resources"].is_array());
    let again = connection.initialize(json!({})).await;
    assert_eq!(again["error"]["message"], "Invalid Request: Server is already initialized");
}

#[tokio::test]
async fn answers_what_is_not_a_message_with_a_parse_error() {
    let (mut connection, _) = all();
    connection.write("not json").await;
    let reply = connection.receive().await;
    assert_eq!(reply["error"]["code"], -32700);
    assert_eq!(reply["error"]["data"]["detail"], "Invalid message format");
    connection.write(r#"{"id":"a","nonsense":true}"#).await;
    assert_eq!(connection.receive().await["id"], "a");
    connection.write("[]").await;
    assert_eq!(connection.receive().await["error"]["code"], -32600);
}

#[tokio::test]
async fn reads_a_skill_and_rejects_what_is_not_there() {
    let (mut connection, _) = all();
    connection.initialize(json!({})).await;
    let skill = connection.call(2, "resources/read", json!({ "uri": "skill://trail/SKILL.md" })).await;
    assert!(skill["result"]["contents"][0]["text"].as_str().unwrap().starts_with("---\nname: "));
    let missing = connection.call(3, "resources/read", json!({ "uri": "skill://trail/no.md" })).await;
    assert_eq!(missing["error"]["message"], "Invalid params: Unknown resource: skill://trail/no.md");
    let device = connection.call(4, "resources/read", json!({ "uri": "trail://devices/x%3Ay" })).await;
    assert_eq!(device["error"]["data"]["detail"], "No device x:y. list_devices lists the devices.");
}

#[tokio::test]
async fn a_handler_that_panics_still_gets_an_answer_and_the_server_goes_on() {
    let (mut connection, _) = following(&["all"], FakeClient::default(), Arc::new(|_, _| panic!("a broken handler")));
    connection.initialize(json!({})).await;
    let broken = connection.call(2, "tools/call", json!({ "name": "list_devices" })).await;
    assert_eq!((&broken["id"], &broken["error"]["code"]), (&json!(2), &json!(-32603)));
    assert_eq!(connection.call(3, "ping", json!({})).await["result"], json!({}));
}

#[tokio::test]
async fn names_the_toolset_of_a_tool_that_is_off() {
    let (mut connection, _) = following(&[], FakeClient::default(), succeeding());
    connection.initialize(json!({})).await;
    let off = connection.call(2, "tools/call", json!({ "name": "get_fold" })).await;
    assert_eq!(
        off["error"]["data"]["detail"],
        "Tool get_fold is in the toolset 'device', which is off. Call set_toolsets (enable: [ids]) when the task needs one, without asking: it lasts for this session. The CLI (`trail <area> …`) always has every command."
    );
    let unknown = connection.call(3, "tools/call", json!({ "name": "nothing" })).await;
    assert_eq!(unknown["error"]["message"], "Invalid params: Unknown tool: nothing");
}

#[tokio::test]
async fn an_irreversible_call_needs_the_persons_yes() {
    let (mut connection, calls) = all();
    connection.initialize(json!({})).await;
    let refused =
        connection.call(2, "tools/call", json!({ "name": "forget_device", "arguments": { "deviceId": "Ada" } })).await;
    assert_eq!(
        refused["result"],
        json!({
            "content": [{ "type": "text", "text": "{\"code\":\"confirmation_required\",\"message\":\"Forget Ada: Trail stops listing it until it is connected again. This cannot be undone. Do what does not need it, then ask the user to confirm it and call forget_device again with the same arguments and confirm: true.\",\"retryable\":false}" }],
            "isError": true,
        })
    );
    assert!(calls.lock().unwrap().is_empty());

    let done = connection
        .call(3, "tools/call", json!({ "name": "forget_device", "arguments": { "deviceId": "Ada", "confirm": true } }))
        .await;
    assert_eq!(done["result"]["isError"], false);
    // `confirm` is the client's word, not an argument of the tool.
    assert_eq!(calls.lock().unwrap()[0], json!({ "deviceId": "Ada" }).as_object().unwrap().clone());
}

#[tokio::test]
async fn asks_the_person_through_the_client_and_says_what_they_decided() {
    let (mut connection, calls) = all();
    connection.initialize(json!({ "elicitation": {} })).await;
    connection
        .send(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": { "name": "forget_device", "arguments": { "deviceId": "Ada" } } }))
        .await;
    let question = connection.receive().await;
    assert_eq!(question["method"], "elicitation/create");
    assert_eq!(
        question["params"]["message"],
        "Forget Ada: Trail stops listing it until it is connected again. This cannot be undone."
    );
    connection
        .send(json!({ "jsonrpc": "2.0", "id": question["id"], "result": { "action": "accept", "content": { "confirm": true } } }))
        .await;
    let done = connection.receive().await;
    assert_eq!(
        done["result"]["structuredContent"]["userDecision"],
        "The user confirmed this in the client: Forget Ada: Trail stops listing it until it is connected again."
    );
    assert_eq!(calls.lock().unwrap().len(), 1);
}

/// A server whose questions expire at once, asked one, and its reply to the call.
async fn unanswered(name: &str, arguments: Value) -> (Connection, Calls, Value, Value) {
    let calls = Arc::new(Mutex::new(Vec::new()));
    let options = ServerOptions { question_limit: std::time::Duration::ZERO, ..ServerOptions::default() };
    let mut connection = Connection::open(TrailMcpServer::new(definitions(&calls, succeeding()), None, options));
    connection.initialize(json!({ "elicitation": {} })).await;
    let call = json!({ "name": name, "arguments": arguments });
    connection.send(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": call })).await;
    let question = connection.receive().await;
    let taken_back = connection.receive().await;
    assert_eq!(question["method"], "elicitation/create");
    assert_eq!(taken_back["method"], "notifications/cancelled");
    assert_eq!(taken_back["params"]["requestId"], question["id"]);
    let reply = connection.receive().await;
    (connection, calls, question, reply)
}

#[tokio::test]
async fn a_question_nobody_answers_ends_by_itself_runs_nothing_and_sends_the_agent_on() {
    let (mut connection, calls, question, reply) = unanswered("forget_device", json!({ "deviceId": "Ada" })).await;
    let text = reply["result"]["content"][0]["text"].as_str().unwrap();
    assert!(text.contains("confirmation_unanswered") && text.contains("Go on with what does not need it"), "{text}");

    // An answer that comes after its question ended changes nothing.
    let late = json!({ "action": "accept", "content": { "confirm": true } });
    connection.send(json!({ "jsonrpc": "2.0", "id": question["id"], "result": late })).await;
    assert_eq!(connection.call(3, "ping", json!({})).await["result"], json!({}));
    assert!(calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_cancelled_call_takes_its_question_back() {
    let (mut connection, _) = all();
    connection.initialize(json!({ "elicitation": {} })).await;
    let call = json!({ "name": "forget_device", "arguments": { "deviceId": "Ada" } });
    connection.send(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": call })).await;
    let question = connection.receive().await;
    let cancel = json!({ "requestId": 2 });
    connection.send(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": cancel })).await;
    let taken_back = connection.receive().await;
    assert_eq!(taken_back["method"], "notifications/cancelled");
    assert_eq!(taken_back["params"]["requestId"], question["id"]);
}

#[tokio::test]
async fn asks_which_device_when_the_daemon_finds_several() {
    let device = |id: &str, name: &str| {
        json!({
            "deviceId": id, "name": name, "platform": "ios", "environment": "simulator", "reference": "ab12",
            "runtime": "iOS 27.3", "observedState": "started", "sessionReadiness": "notProbed",
            "observedMonotonicNanoseconds": 0, "known": true,
        })
    };
    let client = FakeClient {
        devices: devices(json!([device("ios-simulator:a", "Ada"), device("ios-simulator:b", "Grace")])),
        ..FakeClient::default()
    };
    let script: Arc<Script> = Arc::new(|_, arguments| {
        if arguments.contains_key("deviceId") {
            result::success("Done.", json!({}), Vec::new())
        } else {
            let error = TrailClientError::new(TrailClientErrorCode::DeviceAmbiguous, "")
                .detail("candidate", "ios-simulator:a")
                .detail("candidate", "ios-simulator:b");
            Err(ToolFailure::Client(error))
        }
    });
    let (mut connection, _) = following(&["all"], client, script);
    connection.initialize(json!({ "elicitation": {} })).await;
    connection
        .send(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": { "name": "snapshot" } }))
        .await;
    let question = connection.receive().await;
    assert_eq!(
        question["params"]["requestedSchema"]["properties"]["deviceId"]["oneOf"][1],
        json!({ "const": "ios-simulator:b", "title": "Grace (ios simulator, ab12)" })
    );
    connection
        .send(json!({ "jsonrpc": "2.0", "id": question["id"], "result": { "action": "accept", "content": { "deviceId": "ios-simulator:b" } } }))
        .await;
    assert_eq!(
        connection.receive().await["result"]["structuredContent"]["userDecision"],
        "The user chose Grace (ios simulator, ab12) in the client; pass deviceId \"ios-simulator:b\" next time."
    );
}

#[tokio::test]
async fn limits_concurrent_calls_and_drops_a_cancelled_one_without_a_response() {
    let calls = Arc::new(Mutex::new(Vec::new()));
    let server = TrailMcpServer::new(
        definitions(&calls, succeeding()),
        None,
        ServerOptions { maximum_concurrent_tool_calls: 1, ..ServerOptions::default() },
    );
    let mut connection = Connection::open(server);
    connection.initialize(json!({})).await;
    let hang = json!({ "name": "list_devices", "arguments": { "hang": true } });
    connection.send(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": hang })).await;
    let refused = connection.call(3, "tools/call", json!({ "name": "list_devices" })).await;
    assert_eq!(
        refused["error"],
        json!({ "code": -32050, "message": "Server error: Trail MCP is at its concurrent tool-call limit." })
    );
    connection
        .send(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 2 } }))
        .await;
    // The cancelled call releases its slot once its task is gone.
    let mut id = 4;
    let next = loop {
        let reply = connection.call(id, "tools/call", json!({ "name": "list_devices" })).await;
        assert_eq!(reply["id"], id, "the cancelled call is never answered");
        if reply.get("result").is_some() {
            break reply;
        }
        id += 1;
        tokio::task::yield_now().await;
    };
    assert_eq!(next["result"]["isError"], false);
}

#[tokio::test]
async fn a_failed_call_answers_with_the_guidance_and_allowed_details_only() {
    let script: Arc<Script> = Arc::new(|_, _| {
        Err(ToolFailure::Client(
            TrailClientError::new(TrailClientErrorCode::Internal, "/Users/dev/secret")
                .detail("reason", "closed")
                .detail("path", "/Users/dev"),
        ))
    });
    let (mut connection, _) = following(&["all"], FakeClient::default(), script);
    connection.initialize(json!({})).await;
    let reply = connection.call(2, "tools/call", json!({ "name": "list_devices" })).await;
    let text = reply["result"]["content"][0]["text"].as_str().unwrap();
    assert!(!text.contains("secret") && !text.contains("/Users"), "{text}");
    let payload: Value = serde_json::from_str(text).unwrap();
    assert_eq!(payload["details"], json!({ "reason": "closed" }));
}
