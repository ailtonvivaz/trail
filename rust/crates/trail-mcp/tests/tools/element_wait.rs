//! `wait_for_element` takes the input tools' query and reaches the client's element wait, never the
//! fingerprint wait.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client_models::*;

use crate::tools::daemon::{ElementWait, FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};
use crate::tools::fixtures;

const DEVICE: &str = "ios:simulator-1";
const APPLICATION: &str = "com.example.Sample";

fn satisfied(wait: &ElementWait) -> SynchronizationWaitResult {
    model(json!({
        "synchronization": {
            "mode": "element",
            "signal": "semantic",
            "terminal": "satisfied",
            "changed": true,
            "observationCount": 2,
            "timing": { "totalNanoseconds": 200_000_000 },
            "element": {
                "until": wait.condition.until,
                "satisfied": true,
                "state": "present",
                "matchedBy": "exact",
                "textMatchedBy": "exact",
                "candidateCount": 1,
                "element": {
                    "label": "Pagar",
                    "value": "Pagar R$ 10",
                    "role": "button",
                    "enabled": true,
                    "onScreen": true,
                },
            },
        },
        "metadata": metadata(),
    }))
}

fn daemon() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        wait_for_element: Some(Box::new(|wait| Ok(satisfied(&wait)))),
        capture_perception_snapshot: Some(Box::new(|_| Ok(model(fixtures::full_snapshot_wire(DEVICE, APPLICATION))))),
        ..Handlers::default()
    })
}

fn condition(value: Value) -> ElementWaitCondition {
    model(value)
}

fn waited(application_id: Option<&str>, condition: ElementWaitCondition, timeout: u64, poll: u64) -> Invocation {
    Invocation::ElementWait(ElementWait {
        device_id: DEVICE.into(),
        application_id: application_id.map(str::to_owned),
        condition,
        timeout_milliseconds: timeout,
        poll_interval_milliseconds: poll,
    })
}

#[tokio::test]
async fn dispatches_one_element_wait_with_the_query_and_condition() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({
        "deviceId": DEVICE,
        "applicationId": APPLICATION,
        "timeoutMilliseconds": 4_000,
        "pollIntervalMilliseconds": 200,
        "query": { "value": "Pagar", "role": "button" },
        "until": "hasText",
        "text": "Pagar R$ 10",
    });
    let result = server.call("wait_for_element", arguments).await;
    let output = result.output();
    assert_eq!(output["terminal"], "satisfied");
    assert_eq!(output["element"]["state"], "present");
    assert!(output.get("synchronization").is_none());
    let expected = condition(json!({
        "query": { "value": "Pagar", "role": "button" },
        "until": "hasText",
        "text": "Pagar R$ 10",
    }));
    assert_eq!(daemon.invocations(), [waited(Some(APPLICATION), expected, 4_000, 200)]);
}

#[tokio::test]
async fn an_element_wait_never_reads_the_remembered_observation() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    let target = json!({ "deviceId": DEVICE, "applicationId": APPLICATION });
    server.call("snapshot", target.clone()).await.output();
    let mut arguments = target;
    arguments["query"] = json!({ "value": "Pagar" });
    arguments["until"] = json!("appears");
    server.call("wait_for_element", arguments).await.output();
    // The element wait has no baseline at all, and no fingerprint wait ran.
    let invocations = daemon.invocations();
    assert_eq!(invocations.len(), 2);
    assert!(matches!(invocations[1], Invocation::ElementWait(_)), "{invocations:?}");
}

#[tokio::test]
async fn an_omitted_app_reaches_the_runtime_in_one_wait() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    let arguments = json!({ "query": { "value": "Go" }, "until": "appears" });
    server.call("wait_for_element", arguments).await.output();
    let expected = condition(json!({ "query": { "value": "Go" }, "until": "appears" }));
    assert_eq!(
        daemon.invocations(),
        [waited(
            None,
            expected,
            SynchronizationLimits::DEFAULT_TIMEOUT_MILLISECONDS,
            SynchronizationLimits::DEFAULT_POLL_INTERVAL_MILLISECONDS,
        )]
    );
}

#[tokio::test]
async fn element_wait_accepts_the_same_label_filter_as_input() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    let mut expected = Vec::new();
    for query in [json!({ "label": "Done" }), json!({ "label": "Amount", "value": "25", "role": "textField" })] {
        let arguments = json!({ "query": query, "until": "appears" });
        server.call("wait_for_element", arguments.clone()).await.output();
        expected.push(waited(
            None,
            condition(arguments),
            SynchronizationLimits::DEFAULT_TIMEOUT_MILLISECONDS,
            SynchronizationLimits::DEFAULT_POLL_INTERVAL_MILLISECONDS,
        ));
    }
    assert_eq!(daemon.invocations(), expected);
}

#[tokio::test]
async fn an_element_goes_only_with_the_element_wait() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    let cases = [
        ("wait_for_settled", json!({ "applicationId": APPLICATION, "query": { "value": "Go" }, "until": "appears" })),
        ("wait_for_element", json!({ "applicationId": APPLICATION })),
        (
            "wait_for_element",
            json!({ "applicationId": APPLICATION, "query": { "value": "Go", "unknown": "Go" }, "until": "appears" }),
        ),
    ];
    for (name, arguments) in cases {
        server.call(name, arguments).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[test]
fn offers_the_element_condition_and_the_input_completion_does_not() {
    let schema = tool("wait_for_element").input_schema;
    let properties = &schema["properties"];
    assert_eq!(properties["until"]["enum"], json!(["appears", "disappears", "actionable", "hasText"]));
    // Text like the command line's argument, or the closed query object.
    let query = properties["query"]["anyOf"].as_array().unwrap();
    assert_eq!(query.first().unwrap()["type"], "string");
    assert_eq!(query.last().unwrap()["additionalProperties"], false);
    assert_eq!(schema["required"], json!(["query", "until"]));

    let completion = tool("tap").input_schema["properties"]["completion"].clone();
    let modes = completion["properties"]["mode"]["enum"].as_array().unwrap();
    assert!(!modes.contains(&json!("element")));
}
