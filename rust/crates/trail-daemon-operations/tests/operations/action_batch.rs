//! Action batches and element assertions.

use serde_json::{Value, json};
use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::FakeSessionStage;
use trail_session::{ActionPlan, ActionPlanStep, ActionPlanStepCall, ActionPlanStepResultVerdict, SecretMask};
use trail_wire::{AgentScreenReader, AgentScreenReferences};

use crate::support::{ACTION, APPLICATION, CORRELATION, DEVICE, Daemon, client};

const BATCH: &str = "11111111-2222-4333-8444-555555555556";

/// A tap that only dispatches: the fake has no screen image to settle a physical step on.
fn tap(index: usize) -> ActionPlanStep {
    let request: api::InputActionRequest = serde_json::from_value(client(json!({
        "actionId": ACTION,
        "action": { "scope": "physical", "kind": "tap", "point": { "x": 0.25, "y": 0.75 } },
        "completion": {
            "mode": "dispatch",
            "timeoutMilliseconds": 500,
            "pollIntervalMilliseconds": 10,
            "quietWindowMilliseconds": 20,
        },
    })))
    .unwrap();
    let request = trail_wire::input_action_request(&request).unwrap();
    ActionPlanStep::new(
        index,
        "tap",
        "tap",
        ActionPlanStepCall::Input {
            action: request.action,
            completion: Some(request.completion),
            scroll_into_view: false,
            expect_screen_reader: None,
        },
    )
}

async fn run(daemon: &Daemon, steps: Vec<ActionPlanStep>) {
    let owner =
        SessionOwnerRequest::new(SessionClientKind::Test, "daemon-operations-tests", "batch", CORRELATION, None)
            .unwrap();
    let device_id = DeviceId::parse(DEVICE).unwrap();
    daemon
        .application
        .run_action_batch(BATCH, &device_id, owner, ActionPlan::new(steps), SecretMask::default())
        .await
        .unwrap();
}

#[tokio::test]
async fn an_id_that_never_ran_is_not_found_and_a_finished_batch_cancels_to_its_result() {
    let daemon = Daemon::new();
    for operation in ["readActionBatch", "cancelActionBatch"] {
        let refused = daemon.refusal(operation, &json!({ "batchId": BATCH })).await;
        assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    }

    run(&daemon, vec![tap(0)]).await;
    let cancelled = daemon.json("cancelActionBatch", &json!({ "batchId": BATCH })).await;
    assert_eq!(cancelled["result"]["verdict"], "passed");
    assert_eq!(cancelled["result"]["batchId"], BATCH);
    assert_eq!(cancelled["result"]["deviceId"], DEVICE);
    assert_eq!(cancelled["metadata"]["correlationId"], CORRELATION);

    let read = daemon.json("readActionBatch", &json!({ "batchId": BATCH })).await;
    assert_eq!(read["detail"]["result"]["verdict"], "passed");
    assert_eq!(read["detail"]["steps"][0]["index"], 0);
    assert_eq!(read["detail"]["steps"][0]["receipt"]["kind"], "tap");
    daemon.assert_idle();
}

#[tokio::test]
async fn every_step_of_a_batch_runs_through_the_single_calls() {
    let daemon = Daemon::new();
    run(&daemon, vec![tap(0), tap(1)]).await;

    let entry = daemon.application.read_action_batch(BATCH).unwrap();
    let verdicts: Vec<_> = entry.result.steps.iter().map(|step| step.verdict).collect();
    assert_eq!(verdicts, [ActionPlanStepResultVerdict::Passed; 2], "{:?}", entry.result.steps);
    assert_eq!(daemon.count(FakeSessionStage::Input), 2);
    daemon.assert_idle();
}

#[tokio::test]
async fn an_assertion_passes_when_the_element_shows_and_not_when_it_does_not() {
    let daemon = Daemon::new();
    for (label, passed) in [("Continue", true), ("Missing", false)] {
        let body = client(json!({
            "applicationId": APPLICATION,
            "element": { "query": { "label": label }, "until": "appears" },
            "timeoutMilliseconds": 200,
        }));
        let answer = daemon.json("assertElement", &body).await;
        assert_eq!(answer["passed"], passed, "{answer}");
        assert_eq!(answer["metadata"]["correlationId"], CORRELATION);
    }
    daemon.assert_idle();
}

#[tokio::test]
async fn a_batch_is_refused_once_the_daemon_stops() {
    let daemon = Daemon::new();
    daemon.application.begin_shutdown().await;
    let device_id = DeviceId::parse(DEVICE).unwrap();
    let owner =
        SessionOwnerRequest::new(SessionClientKind::Test, "daemon-operations-tests", "batch", CORRELATION, None)
            .unwrap();
    let refused = daemon
        .application
        .run_action_batch(BATCH, &device_id, owner, ActionPlan::new(vec![tap(0)]), SecretMask::default())
        .await
        .unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
}

fn batch(steps: Value, secrets: Value) -> Value {
    client(json!({ "batchId": BATCH, "steps": steps, "secrets": secrets }))
}

fn detail<'a>(error: &'a TrailError, key: &str) -> Option<&'a str> {
    error.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str())
}

fn continue_tap() -> Value {
    json!({ "tap": { "query": { "label": "Continue" }, "application": { "kind": "identifier", "identifier": APPLICATION } } })
}

#[tokio::test]
async fn a_batch_runs_every_step_and_answers_one_line_per_step() {
    let daemon = Daemon::new();
    let mut tap = continue_tap();
    tap["timeout"] = "300ms".into();
    // The fake has no screen image to settle a physical step on: it only dispatches.
    let steps = json!([tap, { "press_key": { "key": "return", "completion": { "mode": "dispatch" } } }]);
    let answer = daemon.json("runActionBatch", &batch(steps, json!({}))).await;
    let result = &answer["result"];

    assert_eq!(result["batchId"], BATCH);
    assert_eq!(result["verdict"], "passed", "{result}");
    let summaries: Vec<_> = result["steps"].as_array().unwrap().iter().map(|step| step["summary"].clone()).collect();
    assert_eq!(summaries, [json!("tap label \"Continue\""), json!("press_key return")]);
    assert!(result["synchronization"].is_object(), "{result}");
    assert_eq!(daemon.count(FakeSessionStage::Input), 2);
    daemon.assert_idle();
}

#[tokio::test]
async fn an_element_number_of_the_screen_a_batch_answers_names_that_element() {
    let daemon = Daemon::new();
    let mut body =
        batch(json!([{ "wait_for_settled": { "applicationId": APPLICATION, "timeoutMilliseconds": 300 } }]), json!({}));
    body["perceptionProjection"] = "agent".into();
    let answer = daemon.json("runActionBatch", &body).await;
    let elements = answer["result"]["synchronization"]["terminalSnapshot"]["elements"].as_array().unwrap();
    let shown = elements.iter().find(|element| element["label"] == "Continue").unwrap();
    let number = shown["elementId"].as_str().unwrap().rsplit('-').next().unwrap();
    let reader = AgentScreenReader {
        device_id: DeviceId::parse(DEVICE).unwrap(),
        kind: SessionClientKind::Test,
        instance_id: "daemon-operations-tests".to_owned(),
    };

    let resolved = AgentScreenReferences::shared().resolve(&format!("e{number}"), &reader).unwrap();
    assert!(resolved.stable_id.starts_with(shown["stableId"].as_str().unwrap()));
}

#[tokio::test]
async fn a_bad_step_or_an_unshown_reference_refuses_the_whole_batch_before_anything_runs() {
    let daemon = Daemon::new();
    let unknown = json!([continue_tap(), { "tap": { "query": { "label": "Continue" }, "speed": 3 } }]);
    let error = daemon.refusal("runActionBatch", &batch(unknown, json!({}))).await;
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(detail(&error, "step"), Some("2"));
    assert_eq!(detail(&error, "field"), Some("speed"));

    let stale = json!([continue_tap(), { "tap": { "query": "@e7" } }]);
    let error = daemon.refusal("runActionBatch", &batch(stale, json!({}))).await;
    assert_eq!(error.code, TrailErrorCode::TargetNotFound, "{error:?}");
    assert_eq!(detail(&error, "step"), Some("2"));
    assert_eq!(detail(&error, "reason"), Some("stale_ref"));
    assert_eq!(daemon.count(FakeSessionStage::Input), 0);
}

#[tokio::test]
async fn erasing_app_data_on_a_simulator_needs_no_confirmation() {
    let daemon = Daemon::new();
    let mut tap = continue_tap();
    tap["timeout"] = "300ms".into();
    let steps = json!([tap, { "erase_app": { "operation": "clear_data", "applicationId": APPLICATION } }]);
    let answer = daemon.json("runActionBatch", &batch(steps, json!({}))).await;
    let steps = answer["result"]["steps"].as_array().unwrap();

    assert_eq!(steps[0]["verdict"], "passed", "{answer}");
    assert!(steps.iter().all(|step| step["code"] != "confirmation_required"), "{answer}");
    assert_eq!(daemon.count(FakeSessionStage::Input), 1);
}

#[tokio::test]
async fn a_batch_that_opens_a_url_fills_no_variable_and_variables_stay_in_text_and_query() {
    let daemon = Daemon::new();
    let secrets = json!({ "PASSWORD": "hunter2" });
    let navigation =
        json!([{ "open_url": { "url": "https://example.com/login" } }, { "type_text": { "text": "${PASSWORD}" } }]);
    let error = daemon.refusal("runActionBatch", &batch(navigation, secrets.clone())).await;
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(detail(&error, "tool"), Some("open_url"));

    let launch = json!([{ "launch_app": { "applicationId": APPLICATION, "arguments": ["${PASSWORD}"] } }]);
    let error = daemon.refusal("runActionBatch", &batch(launch, secrets)).await;
    assert_eq!(detail(&error, "field"), Some("arguments"));
    assert_eq!(daemon.count(FakeSessionStage::Input), 0);
}

#[tokio::test]
async fn a_secret_is_never_repeated_in_the_result_or_the_detail() {
    let daemon = Daemon::new();
    let steps = json!([
        { "type_text": { "text": "${PASSWORD}", "completion": { "mode": "dispatch" } } },
        { "wait_for_element": {
            "query": "${PASSWORD}", "until": "appears", "timeoutMilliseconds": 200, "applicationId": APPLICATION,
        } },
    ]);
    let answer = daemon.json("runActionBatch", &batch(steps, json!({ "PASSWORD": "hunter2" }))).await;
    let detail = daemon.json("readActionBatch", &json!({ "batchId": BATCH })).await;
    let steps = answer["result"]["steps"].as_array().unwrap();

    assert_eq!([&steps[0]["verdict"], &steps[1]["verdict"]], ["passed", "failed"], "{answer}");
    assert_eq!(steps[1]["code"], "sync_timeout");
    assert!(!answer.to_string().contains("hunter2"));
    assert!(!detail.to_string().contains("hunter2"));
    assert_eq!(detail["detail"]["steps"][0]["index"], 0);
    assert_eq!(detail["detail"]["steps"][1]["index"], 1);
    assert_eq!(detail["detail"]["steps"][0]["receipt"]["kind"], "type");
}

#[tokio::test]
async fn a_batch_id_that_is_not_a_lowercase_uuid_is_refused() {
    let daemon = Daemon::new();
    let mut body = batch(json!([continue_tap()]), json!({}));
    body["batchId"] = "11111111-2222-4333-8444-55555555555A".into();
    let error = daemon.refusal("runActionBatch", &body).await;
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(detail(&error, "field"), Some("batchId"));
}
