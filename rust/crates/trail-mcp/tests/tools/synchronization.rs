//! `wait_for_screen_change` and `wait_for_settled`.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::*;

use crate::daemon::{
    FakeDaemon, Handlers, HangingCall, Invocation, Server, WaitRequest, metadata, model, tool,
};
use crate::fixtures;

const DEVICE: &str = "ios:simulator-1";
const APPLICATION: &str = "com.example.Sample";
const WAITS: [&str; 3] = ["wait_for_screen_change", "wait_for_settled", "wait_for_element"];

/// A wait answered with the references it was given, as the daemon does.
fn echoed(request: WaitRequest, terminal: &str, failure: Option<&str>) -> SynchronizationWaitResult {
    let mut wire = json!({
        "synchronization": {
            "mode": request.policy.mode,
            "signal": request.policy.signal,
            "terminal": terminal,
            "changed": terminal == "changed" || terminal == "settled",
            "observationCount": 3,
            "timing": { "firstChangeNanoseconds": 10, "settleNanoseconds": 20, "totalNanoseconds": 30 },
        },
        "metadata": metadata(),
    });
    let synchronization = &mut wire["synchronization"];
    if let Some(baseline) = &request.baseline {
        synchronization["baseline"] = serde_json::to_value(baseline).unwrap();
    }
    if let Some(visual) = &request.visual_baseline {
        synchronization["visualBaseline"] = serde_json::to_value(visual).unwrap();
        synchronization["terminalVisualObservation"] = serde_json::to_value(visual).unwrap();
    }
    if let Some(failure) = failure {
        synchronization["failureCode"] = json!(failure);
    }
    model(wire)
}

fn echoing(terminal: &'static str, failure: Option<&'static str>) -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        wait_for_synchronization: Some(Box::new(move |request| Ok(echoed(request, terminal, failure)))),
        ..Handlers::default()
    })
}

fn full_result() -> SynchronizationWaitResult {
    model(json!({
        "synchronization": fixtures::full_synchronization_wire(DEVICE, APPLICATION),
        "metadata": metadata(),
    }))
}

fn delivering() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        wait_for_synchronization: Some(Box::new(|_| Ok(full_result()))),
        capture_perception_snapshot: Some(Box::new(|_| {
            Ok(model(fixtures::full_snapshot_wire(DEVICE, APPLICATION)))
        })),
        ..Handlers::default()
    })
}

fn settled_arguments() -> Value {
    json!({ "deviceId": DEVICE, "applicationId": APPLICATION })
}

fn waited(
    application_id: Option<&str>,
    policy: InputCompletionPolicy,
    baseline: Option<ObservationReference>,
    visual_baseline: Option<VisualObservationReference>,
) -> Invocation {
    Invocation::WaitForSynchronization {
        device_id: DEVICE.into(),
        application_id: application_id.map(str::to_owned),
        policy,
        baseline,
        visual_baseline,
    }
}

fn settled_policy() -> InputCompletionPolicy {
    model(json!({
        "mode": "settled",
        "applicationId": APPLICATION,
        "timeoutMilliseconds": SynchronizationLimits::DEFAULT_TIMEOUT_MILLISECONDS,
        "pollIntervalMilliseconds": SynchronizationLimits::DEFAULT_POLL_INTERVAL_MILLISECONDS,
        "quietWindowMilliseconds": SynchronizationLimits::DEFAULT_QUIET_WINDOW_MILLISECONDS,
    }))
}

#[test]
fn three_tools_one_per_mode_with_closed_schemas_and_read_only_annotations() {
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|tool| tool.name)
        .filter(|name| WAITS.contains(&name.as_str()))
        .collect();
    assert_eq!(published, WAITS);
    for name in WAITS {
        let tool = tool(name);
        let properties = tool.input_schema["properties"].as_object().unwrap();
        assert_eq!(tool.input_schema["$schema"], trail_mcp::schema::DIALECT);
        assert_eq!(tool.input_schema["additionalProperties"], false);
        // The tool name says the mode: no policy object, no mode to fill. The agent carries no
        // reference between calls.
        for hidden in ["policy", "mode", "baseline", "visualBaseline", "detail"] {
            assert!(!properties.contains_key(hidden), "{name} {hidden}");
        }
        assert!(properties.contains_key("format"), "{name}");
        // One closed shape: the brief (no detail).
        let output = tool.output_schema.unwrap();
        assert!(output.get("anyOf").is_none(), "{name}");
        assert_eq!(output["additionalProperties"], false, "{name}");
        let hints = tool.annotations;
        assert!(hints.read_only_hint, "{name}");
        assert!(!hints.destructive_hint && !hints.idempotent_hint && !hints.open_world_hint, "{name}");
    }
    let properties = |name: &str| tool(name).input_schema["properties"].clone();
    assert!(properties("wait_for_settled").get("quietWindowMilliseconds").is_some());
    assert!(properties("wait_for_screen_change").get("quietWindowMilliseconds").is_none());
}

#[tokio::test]
async fn semantic_visual_and_combined_policies_dispatch_exactly_once() {
    for (signal, semantic) in [("semantic", true), ("visual", false), ("semanticAndVisual", true)] {
        let daemon = echoing("settled", None);
        let mut server = Server::start(daemon.clone(), None).await;
        let knobs = json!({
            "signal": signal,
            "timeoutMilliseconds": 2_000,
            "pollIntervalMilliseconds": 50,
            "quietWindowMilliseconds": 200,
            "visualDifferenceThresholdPermille": 42,
        });
        let mut arguments = knobs.clone();
        arguments["deviceId"] = json!(DEVICE);
        let mut policy = knobs;
        policy["mode"] = json!("settled");
        let application = semantic.then_some(APPLICATION);
        if let Some(application) = application {
            arguments["applicationId"] = json!(application);
            policy["applicationId"] = json!(application);
        }
        let result = server.call("wait_for_settled", arguments).await;
        assert_eq!(result.output()["terminal"], "settled", "{signal}");
        assert_eq!(daemon.invocations(), [waited(application, model(policy), None, None)], "{signal}");
    }
}

#[tokio::test]
async fn a_fully_populated_wait_result_conforms_to_the_closed_output_schema() {
    let mut server = Server::start(delivering(), None).await;
    for format in ["compact", "full"] {
        let mut arguments = settled_arguments();
        arguments["format"] = json!(format);
        server.call("wait_for_settled", arguments).await.output();
    }
}

#[tokio::test]
async fn a_brief_answers_terminal_changed_and_the_screen_and_takes_no_baseline() {
    let mut server = Server::start(delivering(), None).await;
    let brief = server.call("wait_for_settled", settled_arguments()).await;
    let brief = brief.output();
    assert!(brief.get("terminal").is_some() && brief.get("changed").is_some());
    assert!(brief.get("synchronization").is_none() && brief.get("metadata").is_none());
    assert!(!brief["screen"]["lines"].as_array().unwrap().is_empty());

    let mut full = settled_arguments();
    full["format"] = json!("full");
    let full = server.call("wait_for_settled", full).await;
    assert!(full.output()["screen"].get("elements").is_some());
    assert!(full.output()["screen"].get("lines").is_none());

    for key in ["baseline", "visualBaseline"] {
        let mut arguments = settled_arguments();
        arguments[key] = json!({});
        let refusal = server.call("wait_for_settled", arguments).await.refusal();
        assert_eq!(refusal, format!("Unknown argument: {key}."));
    }
}

#[tokio::test]
async fn a_change_wait_without_a_stored_observation_says_to_read_the_screen_first() {
    let daemon = echoing("changed", None);
    let mut server = Server::start(daemon.clone(), None).await;
    let refusal = server.call("wait_for_screen_change", settled_arguments()).await.refusal();
    assert_eq!(refusal, NO_OBSERVATION_GUIDANCE);
    assert!(NO_OBSERVATION_GUIDANCE.contains("snapshot"));
    assert_eq!(daemon.invocations(), []);
}

/// `SynchronizationTool.noObservationGuidance`.
const NO_OBSERVATION_GUIDANCE: &str = "No screen to wait from yet. Read the screen with snapshot (or act with \
                                       an input tool such as tap) first, then wait for a change; or use \
                                       wait_for_settled to wait for the screen to stop moving.";

#[tokio::test]
async fn a_change_waits_from_the_observation_stored_for_that_device_and_application() {
    let daemon = FakeDaemon::new(Handlers {
        wait_for_synchronization: Some(Box::new(|request| Ok(echoed(request, "changed", None)))),
        capture_perception_snapshot: Some(Box::new(|(device, application)| {
            let application = application.unwrap();
            Ok(model(fixtures::full_snapshot_wire(&device, &application)))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("snapshot", settled_arguments()).await.output();
    // Another application on the same device must not leak into this wait.
    let other = json!({ "deviceId": DEVICE, "applicationId": "com.example.Other" });
    server.call("snapshot", other).await.output();
    let mut arguments = settled_arguments();
    arguments["signal"] = json!("semantic");
    arguments["timeoutMilliseconds"] = json!(2_000);
    arguments["pollIntervalMilliseconds"] = json!(50);
    server.call("wait_for_screen_change", arguments).await.output();

    let seen: PerceptionSnapshot = model(fixtures::full_snapshot_wire(DEVICE, APPLICATION));
    let policy: InputCompletionPolicy = model(json!({
        "mode": "change",
        "signal": "semantic",
        "applicationId": APPLICATION,
        "timeoutMilliseconds": 2_000,
        "pollIntervalMilliseconds": 50,
        "quietWindowMilliseconds": SynchronizationLimits::DEFAULT_QUIET_WINDOW_MILLISECONDS,
    }));
    assert_eq!(daemon.invocations().last(), Some(&waited(Some(APPLICATION), policy, Some(seen.reference()), None)));
}

#[tokio::test]
async fn a_wait_that_delivers_a_screen_becomes_the_next_baseline() {
    let daemon = delivering();
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("wait_for_settled", settled_arguments()).await.output();
    server.call("wait_for_screen_change", settled_arguments()).await.output();

    let delivered = full_result().synchronization;
    let Some(Invocation::WaitForSynchronization { baseline, visual_baseline, .. }) = daemon.invocations().pop() else {
        panic!("no wait");
    };
    assert_eq!(baseline, delivered.terminal_snapshot.map(|snapshot| snapshot.reference()));
    assert_eq!(visual_baseline, delivered.terminal_visual_observation);
}

#[tokio::test]
async fn settled_never_reads_the_memory_and_takes_the_defaults() {
    let daemon = delivering();
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("snapshot", settled_arguments()).await.output();
    let result = server.call("wait_for_settled", settled_arguments()).await;
    result.output();
    assert_eq!(daemon.invocations().last(), Some(&waited(Some(APPLICATION), settled_policy(), None, None)));
}

#[tokio::test]
async fn the_waits_take_no_policy_or_mode() {
    let daemon = echoing("settled", None);
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({ "deviceId": DEVICE, "policy": { "mode": "settled" } });
    assert_eq!(server.call("wait_for_settled", arguments).await.refusal(), "Unknown argument: policy.");
    let arguments = json!({ "deviceId": DEVICE, "mode": "dispatch" });
    assert_eq!(server.call("wait_for_settled", arguments).await.refusal(), "Unknown argument: mode.");
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn a_terminal_timeout_remains_a_successful_structured_result() {
    let mut server = Server::start(echoing("timedOut", Some("timeout")), None).await;
    let result = server.call("wait_for_settled", settled_arguments()).await;
    assert_eq!(result.output()["terminal"], "timedOut");
    assert_eq!(result.output()["failureCode"], "timeout");
}

#[tokio::test]
async fn a_client_timeout_reaches_the_server_error_mapper() {
    let daemon = FakeDaemon::new(Handlers {
        wait_for_synchronization: Some(Box::new(|_| {
            Err(TrailClientError::new(TrailClientErrorCode::Timeout, "The wait expired."))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    let error = server.call("wait_for_settled", settled_arguments()).await.error();
    assert_eq!(error["code"], "timeout");
}

#[tokio::test]
async fn cancellation_reaches_the_pending_client_call() {
    let hanging = Arc::new(HangingCall::default());
    let daemon = FakeDaemon::new(Handlers { hanging_wait: Some(hanging.clone()), ..Handlers::default() });
    let mut server = Server::start(daemon.clone(), None).await;
    let id = server.start_call("wait_for_settled", settled_arguments()).await;
    hanging.started.notified().await;
    server.cancel(id).await;
    hanging.dropped.notified().await;
    // The cancelled call is not answered: the next message is the ping's.
    assert_ne!(server.ping().await["id"], id);
    assert_eq!(daemon.invocations().len(), 1);
}
