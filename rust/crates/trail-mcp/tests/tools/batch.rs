//! `run_batch`, `get_batch` and `assert_element`.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use serde_json::{Value, json};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::*;
use trail_mcp::result::ToolFailure;
use trail_mcp::tool_context::ToolContext;

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, model};
use crate::tools::fixtures;

const DEVICE: &str = "ios-simulator:batch";

fn batch_result() -> TrailActionBatchResult {
    model(json!({
        "batchId": "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a",
        "deviceId": DEVICE,
        "verdict": "passed",
        "startedAt": "2027-01-15T08:00:00Z",
        "steps": [
            { "index": 0, "tool": "fill", "summary": "fill @e3", "verdict": "passed" },
            { "index": 1, "tool": "tap", "summary": "tap \"Save\"", "verdict": "passed" },
        ],
    }))
}

async fn server(daemon: Arc<FakeDaemon>, variables: &'static [(&'static str, &'static str)]) -> Server {
    let mut context = ToolContext::new(daemon.clone(), Some(DEVICE.into()));
    context.environment = Arc::new(move |name| {
        variables.iter().find(|(variable, _)| *variable == name).map(|(_, value)| (*value).to_owned())
    });
    Server::over(context, daemon).await
}

#[tokio::test]
async fn steps_go_through_as_written_with_only_the_variables_they_name() {
    let daemon =
        FakeDaemon::new(Handlers { run_action_batch: Some(Box::new(|_| Ok(batch_result()))), ..Handlers::default() });
    let mut server = server(
        daemon.clone(),
        &[("TRAIL_VAR_PASSWORD", "hunter2"), ("TRAIL_VAR_UNUSED", "x"), ("GITHUB_TOKEN", "never-read")],
    )
    .await;
    let steps = json!([
        { "fill": { "query": "@e3", "text": "${PASSWORD}" } },
        { "tap": { "query": "Save" }, "timeout": "5s" },
    ]);
    let result = server.call("run_batch", json!({ "steps": steps })).await;
    assert_eq!(result.output()["verdict"], "passed");
    assert_eq!(result.output()["steps"].as_array().unwrap().len(), 2);
    let [Invocation::RunActionBatch { device_id, steps: sent, secrets, .. }] = &daemon.invocations()[..] else {
        panic!("{:?}", daemon.invocations());
    };
    assert_eq!(device_id, DEVICE);
    assert_eq!(serde_json::to_value(sent).unwrap(), steps);
    assert_eq!(serde_json::to_value(secrets).unwrap(), json!({ "PASSWORD": "hunter2" }));
}

#[tokio::test]
async fn get_batch_without_an_id_reads_the_batch_started_last_even_a_cancelled_one() {
    let daemon = FakeDaemon::new(Handlers {
        run_action_batch: Some(Box::new(|_| Err(TrailClientError::new(TrailClientErrorCode::Cancelled, "cancelled")))),
        read_action_batch: Some(Box::new(|_| {
            Ok(model(json!({ "result": serde_json::to_value(batch_result()).unwrap(), "steps": [] })))
        })),
        ..Handlers::default()
    });
    let mut server = server(daemon.clone(), &[]).await;
    let error = server.call("run_batch", json!({ "steps": [{ "go_home": {} }] })).await.error();
    assert_eq!(error["code"], "cancelled");
    server.call("get_batch", json!({})).await.output();

    let invocations = daemon.invocations();
    let [Invocation::RunActionBatch { batch_id: started, .. }, Invocation::ReadActionBatch { batch_id: read }] =
        &invocations[..]
    else {
        panic!("{invocations:?}");
    };
    assert_eq!(read, started);
    let groups: Vec<usize> = read.split('-').map(str::len).collect();
    assert_eq!(groups, [8, 4, 4, 4, 12]);
    assert!(read.chars().all(|c| c == '-' || c.is_ascii_digit() || ('a'..='f').contains(&c)), "{read}");
}

#[tokio::test]
async fn a_refused_batch_does_not_take_the_place_of_the_one_that_ran() {
    let refuse = Arc::new(AtomicBool::new(true));
    let refused = refuse.clone();
    let daemon = FakeDaemon::new(Handlers {
        run_action_batch: Some(Box::new(move |_| {
            if refused.load(Ordering::SeqCst) {
                return Err(TrailClientError::new(TrailClientErrorCode::InvalidArgument, "Nothing ran."));
            }
            Ok(batch_result())
        })),
        read_action_batch: Some(Box::new(|_| {
            Ok(model(json!({ "result": serde_json::to_value(batch_result()).unwrap(), "steps": [] })))
        })),
        ..Handlers::default()
    });
    let mut server = server(daemon.clone(), &[]).await;
    let steps = json!({ "steps": [{ "go_home": {} }] });

    server.call("run_batch", steps.clone()).await.error();
    server.call("get_batch", json!({})).await.error();
    assert_eq!(daemon.invocations().len(), 1, "no batch ran, so the daemon is not asked for one");

    refuse.store(false, Ordering::SeqCst);
    server.call("run_batch", steps.clone()).await.output();
    refuse.store(true, Ordering::SeqCst);
    server.call("run_batch", steps).await.error();
    server.call("get_batch", json!({})).await.output();

    let invocations = daemon.invocations();
    let [_, Invocation::RunActionBatch { batch_id: ran, .. }, _, Invocation::ReadActionBatch { batch_id: read }] =
        &invocations[..]
    else {
        panic!("{invocations:?}");
    };
    assert_eq!(read, ran);
}

#[tokio::test]
async fn a_name_without_a_value_is_refused_before_the_daemon_hears_of_the_batch() {
    let daemon = FakeDaemon::new(Handlers::default());
    let mut server = server(daemon.clone(), &[("PASSWORD", "hunter2")]).await;
    let steps = json!([{ "type_text": { "text": "${PASSWORD}" } }]);
    let error = server.call("run_batch", json!({ "steps": steps.clone() })).await.error();
    assert_eq!(error["code"], "invalid_argument");
    assert_eq!(error["details"], json!({ "variable": "PASSWORD" }));
    assert_eq!(daemon.invocations(), []);

    // The handler's own error carries the words; the server publishes only its safe payload.
    let mut context = ToolContext::new(daemon.clone(), Some(DEVICE.to_owned()));
    context.environment = Arc::new(|name| (name == "PASSWORD").then(|| "hunter2".to_owned()));
    let definition = trail_mcp::catalog::definitions(context)
        .into_iter()
        .find(|definition| definition.tool.name == "run_batch")
        .unwrap();
    let mut arguments = serde_json::Map::new();
    arguments.insert("steps".into(), steps);
    let Err(ToolFailure::Client(failed)) = definition.handler.call(arguments).await else {
        panic!("the batch was not refused");
    };
    assert_eq!(failed.code, TrailClientErrorCode::InvalidArgument);
    assert_eq!(failed.message, "No value for ${PASSWORD}. Set TRAIL_VAR_PASSWORD in the environment.");
    assert_eq!(failed.details, [TrailErrorDetail::new("variable", "PASSWORD")]);
}

fn asserting(passed: bool) -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        assert_element: Some(Box::new(move |_| {
            Ok(model(json!({
                "passed": passed,
                "synchronization": fixtures::full_synchronization_wire(DEVICE, "com.example.Sample"),
            })))
        })),
        ..Handlers::default()
    })
}

fn asserted(condition: Value) -> Invocation {
    Invocation::AssertElement { device_id: DEVICE.into(), condition: model(condition) }
}

#[tokio::test]
async fn assert_element_forwards_labels_and_still_rejects_unknown_query_fields() {
    let daemon = asserting(true);
    let mut server = server(daemon.clone(), &[]).await;
    let args = json!({"query":{"label":"Zoom","role":"button"},"until":"actionable"});
    let mut unknown = args.clone();
    unknown["query"]["unknown"] = json!("Zoom");
    server.call("assert_element", unknown).await.refusal();
    let result = server.call("assert_element", args.clone()).await;
    assert_eq!(result.output()["passed"], true);
    assert_eq!(daemon.invocations(), [asserted(args)]);
}

#[tokio::test]
async fn assert_element_reads_a_text_query_as_the_command_line_does() {
    let daemon = asserting(false);
    let mut server = server(daemon.clone(), &[]).await;
    let result = server.call("assert_element", json!({ "query": "@e7", "until": "appears" })).await;
    assert_eq!(result.output()["passed"], false);
    assert_eq!(daemon.invocations(), [asserted(json!({ "query": { "elementId": "e7" }, "until": "appears" }))]);
}

#[tokio::test]
async fn assert_element_reads_text_that_only_starts_like_a_reference_as_a_value() {
    let daemon = asserting(true);
    let mut server = server(daemon.clone(), &[]).await;
    server.call("assert_element", json!({ "query": "@elena", "until": "appears" })).await.output();
    assert_eq!(daemon.invocations(), [asserted(json!({ "query": { "value": "@elena" }, "until": "appears" }))]);
}
