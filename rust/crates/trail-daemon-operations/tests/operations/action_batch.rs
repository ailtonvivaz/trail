//! Action batches and element assertions.

use serde_json::json;
use trail_api as api;
use trail_base::{DeviceId, TrailErrorCode};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::FakeSessionStage;
use trail_session::{ActionPlan, ActionPlanStep, ActionPlanStepCall, ActionPlanStepResultVerdict, SecretMask};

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
