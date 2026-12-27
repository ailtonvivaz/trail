//! `list_crashes` and `get_crash`.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model};
use crate::tools::more_support::{Log, Session};

const TOOLS: [&str; 2] = ["list_crashes", "get_crash"];
const ID: &str = "01JCRASH000000000000000000";

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    List(CrashListQuery),
    Read(String, api::CrashDetail, Option<Duration>),
}

#[derive(Default)]
struct Client {
    session: Option<String>,
    empty: bool,
    log: Log<Invocation>,
}

fn frame() -> Value {
    json!({
        "index": 1, "image": "Example", "symbol": "f()", "symbolOffset": 12, "imageOffset": 4_096,
        "file": "App.swift", "line": 9, "raw": "at f(App.swift:9)",
    })
}

/// Every optional field set: a closed schema must still accept it.
fn summary() -> Value {
    json!({
        "id": ID,
        "deviceId": "ios-simulator:11111111-2222-3333-4444-555555555555",
        "applicationId": "com.example.app",
        "processName": "Example",
        "pid": 42,
        "processRole": "application",
        "discovery": "live",
        "kind": "objc_exception",
        "completeness": "provisional",
        "pendingReason": "awaiting_system_report",
        "occurredAt": "2027-01-15T08:00:00Z",
        "exception": {
            "type": "EXC_CRASH", "signal": "SIGABRT", "subtype": "s", "codes": "0x0",
            "termination": "Abort trap: 6",
        },
        "message": "*** Terminating app due to uncaught exception",
        "application": { "version": "1.0", "build": "1" },
        "frames": [frame()],
    })
}

fn report() -> Value {
    let mut report = summary();
    let fields = report.as_object_mut().unwrap();
    fields.remove("frames");
    fields.remove("pendingReason");
    report["completeness"] = json!("complete");
    report["crashedThread"] =
        json!({ "index": 0, "name": "main", "queue": "com.apple.main-thread", "frames": [frame()] });
    report["exceptionFrames"] = json!([frame()]);
    report["javascriptFrames"] =
        json!([{ "functionName": "App", "url": "index.bundle", "line": 3, "column": 9, "isInternal": true }]);
    report["osVersion"] = json!("iOS 27.0");
    report["systemReportId"] = json!("INCIDENT");
    report["sources"] = json!([{
        "kind": "system_report", "reference": "/x.ips", "file": "sources/x.ips", "excerpt": "raw",
        "capturedAt": "2027-01-15T08:00:00Z", "systemReportId": "INCIDENT",
    }]);
    report
}

#[async_trait]
impl TrailMcpClient for Client {
    fn device_session_id(&self) -> Option<String> {
        self.session.clone()
    }

    async fn list_crashes(&self, query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        self.log.push(Invocation::List(query));
        let crashes = if self.empty { Vec::new() } else { vec![model(summary())] };
        Ok(CrashListResult { crashes, metadata: model(metadata()) })
    }

    async fn read_crash(
        &self,
        reference: &str,
        detail: api::CrashDetail,
        wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        self.log.push(Invocation::Read(reference.into(), detail, wait));
        Ok(CrashReadResult {
            summary: model(summary()),
            report: Some(model(report())),
            path: format!("/tmp/crashes/{ID}"),
            metadata: model(metadata()),
        })
    }
}

fn queries(client: &Client) -> Vec<CrashListQuery> {
    client
        .log
        .entries()
        .into_iter()
        .filter_map(|invocation| match invocation {
            Invocation::List(query) => Some(query),
            Invocation::Read(..) => None,
        })
        .collect()
}

#[tokio::test]
async fn list_sends_the_filters_and_conforms_to_the_closed_output_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments =
        json!({ "action": "list", "applicationId": "com.example.app", "includeSystem": true, "since": "10m" });
    // The session holds the answer to the output schema.
    session.routed(&TOOLS, arguments).await.output();
    let queries = queries(&client);
    assert_eq!(queries.len(), 1);
    assert_eq!(queries[0].application_id.as_deref(), Some("com.example.app"));
    assert!(queries[0].include_system);
    assert!(queries[0].since.is_some());
}

#[tokio::test]
async fn read_full_waits_as_asked_and_conforms() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "action": "read", "crashId": "01JC", "detail": "full", "waitSeconds": 20 });
    session.routed(&TOOLS, arguments).await.output();
    assert_eq!(
        client.log.entries(),
        [Invocation::Read("01JC".into(), api::CrashDetail::Full, Some(Duration::from_secs(20)))]
    );
}

#[tokio::test]
async fn crash_filters_bind_only_the_environment_default() {
    let cases = [
        (Some("Phone"), None, Some("@session:mcp-reader:Phone")),
        (Some("Phone"), Some("Other"), Some("Other")),
        (None, None, None),
    ];
    for (environment, explicit, expected) in cases {
        let client = Arc::new(Client { session: Some("mcp-reader".into()), empty: true, ..Client::default() });
        let mut session = Session::start(client.clone(), environment).await;
        let mut arguments = json!({ "action": "list" });
        if let Some(explicit) = explicit {
            arguments["deviceId"] = json!(explicit);
        }
        session.routed(&TOOLS, arguments).await.output();
        let devices: Vec<Option<String>> = queries(&client).into_iter().map(|query| query.device_id).collect();
        assert_eq!(devices, [expected.map(str::to_owned)]);
    }
}

#[tokio::test]
async fn read_refuses_a_wait_over_30_s_and_a_missing_crash_id() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client, None).await;
    let long = json!({ "action": "read", "crashId": "x", "waitSeconds": 31 });
    assert!(session.routed(&TOOLS, long).await.is_error());
    assert!(session.routed(&TOOLS, json!({ "action": "read" })).await.is_error());
}
