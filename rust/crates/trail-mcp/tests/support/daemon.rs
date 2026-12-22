//! A scripted daemon client and a server over it: a test calls a published tool through `tools/call`
//! and reads both the result and what the daemon was asked.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::sync::Notify;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use trail_client::{InputOptions, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_api as api;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::tool_context::ToolContext;
use trail_mcp::{ServerOptions, TrailMcpServer, catalog};

use super::schema;

/// One request the daemon received.
#[derive(Debug, Clone, PartialEq)]
pub enum Invocation {
    PerformInput {
        device_id: String,
        action: InputAction,
        action_id: Option<String>,
        completion: InputCompletionPolicy,
        scroll_into_view: bool,
    },
    ScreenInfo {
        device_id: String,
    },
    CaptureScreenImage {
        device_id: String,
    },
    CapturePerceptionSnapshot {
        device_id: String,
        application_id: Option<String>,
    },
    WaitForSynchronization {
        device_id: String,
        application_id: Option<String>,
        policy: InputCompletionPolicy,
        baseline: Option<ObservationReference>,
        visual_baseline: Option<VisualObservationReference>,
    },
    RunActionBatch {
        device_id: String,
        steps: Vec<TrailActionBatchStep>,
        secrets: BTreeMap<String, String>,
        batch_id: String,
    },
    ReadActionBatch {
        batch_id: String,
    },
    AssertElement {
        device_id: String,
        condition: ElementWaitCondition,
    },
    ElementWait(ElementWait),
    Scroll {
        device_id: String,
        request: ScrollRequest,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct ElementWait {
    pub device_id: String,
    pub application_id: Option<String>,
    pub condition: ElementWaitCondition,
    pub timeout_milliseconds: u64,
    pub poll_interval_milliseconds: u64,
}

type Script<Arguments, Answer> = Option<Box<dyn Fn(Arguments) -> TrailClientResult<Answer> + Send + Sync>>;

/// What each operation answers. An operation a test did not script is unavailable.
#[derive(Default)]
pub struct Handlers {
    pub perform_input: Script<(String, InputAction), ActionReceipt>,
    pub screen_info: Script<String, ScreenInfo>,
    pub capture_screen_image: Script<String, ScreenCapture>,
    pub capture_perception_snapshot: Script<(String, Option<String>), PerceptionSnapshot>,
    pub wait_for_synchronization: Script<WaitRequest, SynchronizationWaitResult>,
    pub wait_for_element: Script<ElementWait, SynchronizationWaitResult>,
    pub scroll: Script<(String, ScrollRequest), ScrollResult>,
    pub run_action_batch: Script<String, TrailActionBatchResult>,
    pub read_action_batch: Script<String, TrailActionBatchDetail>,
    pub assert_element: Script<ElementWaitCondition, TrailElementAssertion>,
    /// A synchronization wait that never answers; it says when it started and when it was dropped.
    pub hanging_wait: Option<Arc<HangingCall>>,
}

/// What a synchronization wait asked.
pub struct WaitRequest {
    pub policy: InputCompletionPolicy,
    pub baseline: Option<ObservationReference>,
    pub visual_baseline: Option<VisualObservationReference>,
}

#[derive(Default)]
pub struct HangingCall {
    pub started: Notify,
    pub dropped: Notify,
}

#[derive(Default)]
pub struct FakeDaemon {
    pub handlers: Handlers,
    log: Mutex<Vec<Invocation>>,
}

impl FakeDaemon {
    pub fn new(handlers: Handlers) -> Arc<Self> {
        Arc::new(Self { handlers, log: Mutex::default() })
    }

    pub fn invocations(&self) -> Vec<Invocation> {
        self.log.lock().unwrap().clone()
    }

    fn record(&self, invocation: Invocation) {
        self.log.lock().unwrap().push(invocation);
    }
}

fn scripted<Arguments, Answer>(
    script: &Script<Arguments, Answer>,
    arguments: Arguments,
) -> TrailClientResult<Answer> {
    match script {
        Some(script) => script(arguments),
        None => Err(TrailClientError::new(TrailClientErrorCode::Internal, "The test scripted no answer.")),
    }
}

#[async_trait]
impl TrailMcpClient for FakeDaemon {
    async fn perform_agent_input(
        &self,
        device_id: &str,
        action: &InputAction,
        options: InputOptions,
    ) -> TrailClientResult<ActionReceipt> {
        self.record(Invocation::PerformInput {
            device_id: device_id.to_owned(),
            action: action.clone(),
            action_id: options.action_id,
            completion: options.completion,
            scroll_into_view: options.scroll_into_view,
        });
        scripted(&self.handlers.perform_input, (device_id.to_owned(), action.clone()))
    }

    async fn run_action_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailActionBatchResult> {
        self.record(Invocation::RunActionBatch {
            device_id: device_id.to_owned(),
            steps: steps.to_vec(),
            secrets: secrets.clone(),
            batch_id: batch_id.to_owned(),
        });
        scripted(&self.handlers.run_action_batch, device_id.to_owned())
    }

    async fn read_action_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        self.record(Invocation::ReadActionBatch { batch_id: batch_id.to_owned() });
        scripted(&self.handlers.read_action_batch, batch_id.to_owned())
    }

    async fn assert_element(
        &self,
        device_id: &str,
        _application_id: Option<&str>,
        condition: &ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: Option<u64>,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailElementAssertion> {
        self.record(Invocation::AssertElement { device_id: device_id.to_owned(), condition: condition.clone() });
        scripted(&self.handlers.assert_element, condition.clone())
    }

    async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        self.record(Invocation::ScreenInfo { device_id: device_id.to_owned() });
        scripted(&self.handlers.screen_info, device_id.to_owned())
    }

    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        self.record(Invocation::CaptureScreenImage { device_id: device_id.to_owned() });
        scripted(&self.handlers.capture_screen_image, device_id.to_owned())
    }

    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        _include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        let application_id = application_id.map(str::to_owned);
        self.record(Invocation::CapturePerceptionSnapshot {
            device_id: device_id.to_owned(),
            application_id: application_id.clone(),
        });
        scripted(&self.handlers.capture_perception_snapshot, (device_id.to_owned(), application_id))
    }

    async fn wait_for_agent_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: &InputCompletionPolicy,
        baseline: Option<&ObservationReference>,
        visual_baseline: Option<&VisualObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.record(Invocation::WaitForSynchronization {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            policy: policy.clone(),
            baseline: baseline.cloned(),
            visual_baseline: visual_baseline.cloned(),
        });
        if let Some(hanging) = &self.handlers.hanging_wait {
            let hanging = hanging.clone();
            let _dropped = trail_base::OnDrop::new({
                let hanging = hanging.clone();
                move || hanging.dropped.notify_one()
            });
            hanging.started.notify_one();
            std::future::pending::<()>().await;
        }
        scripted(
            &self.handlers.wait_for_synchronization,
            WaitRequest {
                policy: policy.clone(),
                baseline: baseline.cloned(),
                visual_baseline: visual_baseline.cloned(),
            },
        )
    }

    async fn wait_for_agent_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        let wait = ElementWait {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
        };
        self.record(Invocation::ElementWait(wait.clone()));
        scripted(&self.handlers.wait_for_element, wait)
    }

    async fn scroll_agent(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        self.record(Invocation::Scroll { device_id: device_id.to_owned(), request: request.clone() });
        scripted(&self.handlers.scroll, (device_id.to_owned(), request))
    }
}

/// What a `tools/call` answered.
#[derive(Debug)]
pub struct Outcome {
    pub result: Value,
}

impl Outcome {
    pub fn is_error(&self) -> bool {
        self.result["isError"] == true
    }

    /// The structured content of a call that must have succeeded.
    pub fn output(&self) -> &Value {
        assert!(!self.is_error(), "the call failed: {}", self.text());
        &self.result["structuredContent"]
    }

    /// The text blocks, joined.
    pub fn text(&self) -> String {
        self.result["content"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|content| content["text"].as_str())
            .collect()
    }

    /// The payload of a call that must have failed.
    pub fn error(&self) -> Value {
        assert!(self.is_error(), "the call succeeded: {}", self.result);
        serde_json::from_str(&self.text()).expect("a failure is one line of JSON")
    }

    /// Asserts the arguments were refused, and returns why.
    pub fn refusal(&self) -> String {
        let error = self.error();
        assert_eq!(error["code"], "invalid_argument", "{error}");
        error["message"].as_str().unwrap().to_owned()
    }
}

/// One initialized server over the whole catalog.
pub struct Server {
    input: WriteHalf<DuplexStream>,
    output: Lines<BufReader<ReadHalf<DuplexStream>>>,
    next_id: u64,
}

impl Server {
    pub async fn start(daemon: Arc<FakeDaemon>, environment_device_id: Option<&str>) -> Self {
        let context = ToolContext::new(daemon.clone(), environment_device_id.map(str::to_owned));
        Self::over(context, daemon).await
    }

    /// The same, over a context the test prepared.
    pub async fn over(context: ToolContext, daemon: Arc<FakeDaemon>) -> Self {
        let server = TrailMcpServer::new(catalog::definitions(context), Some(daemon), ServerOptions::default());
        let (client, served) = tokio::io::duplex(4 * 1024 * 1024);
        let (read, write) = tokio::io::split(served);
        tokio::spawn(server.serve(BufReader::new(read), write));
        let (output, input) = tokio::io::split(client);
        let mut server = Self { input, output: BufReader::new(output).lines(), next_id: 0 };
        server.request("initialize", json!({ "protocolVersion": "2025-06-18", "capabilities": {} })).await;
        server
    }

    async fn write(&mut self, message: Value) {
        self.input.write_all(format!("{message}\n").as_bytes()).await.unwrap();
    }

    /// Sends a call without waiting for its answer, and returns its id.
    pub async fn start_call(&mut self, name: &str, arguments: Value) -> u64 {
        self.next_id += 1;
        let params = json!({ "name": name, "arguments": arguments });
        self.write(json!({ "jsonrpc": "2.0", "id": self.next_id, "method": "tools/call", "params": params })).await;
        self.next_id
    }

    pub async fn cancel(&mut self, id: u64) {
        let params = json!({ "requestId": id });
        self.write(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": params })).await;
    }

    /// The next message the server writes.
    pub async fn receive(&mut self) -> Value {
        let line = self.output.next_line().await.unwrap().expect("the server is writing");
        serde_json::from_str(&line).unwrap()
    }

    pub async fn ping(&mut self) -> Value {
        self.next_id += 1;
        self.write(json!({ "jsonrpc": "2.0", "id": self.next_id, "method": "ping" })).await;
        self.receive().await
    }

    async fn request(&mut self, method: &str, params: Value) -> Value {
        self.next_id += 1;
        let message = json!({ "jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params });
        self.write(message).await;
        loop {
            let line = self.output.next_line().await.unwrap().expect("the server is writing");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == self.next_id {
                return reply;
            }
        }
    }

    /// Calls a tool. A successful answer must match the tool's published output schema.
    pub async fn call(&mut self, name: &str, arguments: Value) -> Outcome {
        let reply = self.request("tools/call", json!({ "name": name, "arguments": arguments })).await;
        let outcome = Outcome { result: reply["result"].clone() };
        assert!(!outcome.result.is_null(), "{name}: {reply}");
        if !outcome.is_error()
            && let Some(expected) = tool(name).output_schema
        {
            let violations = schema::violations(&outcome.result["structuredContent"], &expected);
            assert!(violations.is_empty(), "{name} output violates its schema: {violations:?}");
        }
        outcome
    }
}

/// The published definition of a tool.
pub fn tool(name: &str) -> trail_mcp::Tool {
    catalog::current().into_iter().find(|tool| tool.name == name).unwrap_or_else(|| panic!("no tool {name}"))
}

/// The metadata of an answer of the daemon.
pub fn metadata() -> Value {
    json!({ "protocolVersion": { "major": 0, "minor": 5 }, "correlationId": "correlation" })
}

/// A model read from its wire form.
pub fn model<T: serde::de::DeserializeOwned>(value: Value) -> T {
    let text = value.to_string();
    serde_json::from_value(value).unwrap_or_else(|error| panic!("{error}: {text}"))
}
