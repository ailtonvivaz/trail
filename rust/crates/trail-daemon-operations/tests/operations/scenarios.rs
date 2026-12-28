//! Scenarios: checking a file, running it and reading or ending its Run.

use serde_json::{Value, json};
use trail_base::{DeviceId, TrailErrorCode};
use trail_daemon_operations::{OperationBody, OperationFailure, OperationReply};
use trail_session::testing::FakeSessionStage;
use trail_workspace::{ScenarioLimits, ScenarioRun};

use crate::support::{DEVICE, Daemon, client};

fn scenario(steps: &str) -> String {
    format!("name: Example\napp: com.example.app\nsteps:\n{steps}\n")
}

fn start(source: &str) -> Value {
    client(json!({ "source": source, "fileName": "example.trail", "env": {} }))
}

async fn finished(daemon: &Daemon, run_id: &str) -> ScenarioRun {
    let mut changes = daemon.application.scenario_run_states().changes(&DeviceId::parse(DEVICE).unwrap());
    while let Some(run) = changes.next().await {
        if run.id == run_id && run.is_finished() {
            return run;
        }
    }
    panic!("the Run states ended")
}

fn body(reply: OperationReply) -> Value {
    match reply {
        OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
        other => panic!("expected a JSON body, got {other:?}"),
    }
}

#[tokio::test]
async fn a_valid_file_answers_its_summary_and_a_file_over_a_limit_the_limit_it_crosses() {
    let daemon = Daemon::new();
    let source = scenario("  - tap: { query: Save }\n    title: Keep");
    let valid = daemon.json("validateScenario", &json!({ "source": source, "fileName": "example.trail" })).await;
    assert_eq!(valid["valid"], true);
    assert_eq!(valid["diagnostics"], json!([]));
    assert_eq!(valid["summary"]["steps"], 1);
    assert_eq!(valid["summary"]["stepCalls"][0]["arguments"], json!({ "query": "Save" }));
    assert_eq!(valid["summary"]["stepCalls"][0]["title"], "Keep");

    let source = scenario(&format!("  - tap: {{ query: {} }}", "[".repeat(100)));
    let deep = daemon.json("validateScenario", &json!({ "source": source, "fileName": "example.trail" })).await;
    assert_eq!(deep["valid"], false);
    assert_eq!(deep["diagnostics"][0]["code"], "tooLarge");
    assert_eq!(deep["diagnostics"][0]["limit"], json!({ "kind": "nesting", "maximum": ScenarioLimits::DEPTH }));
}

#[tokio::test]
async fn an_invalid_file_starts_nothing_and_answers_its_diagnostics() {
    let daemon = Daemon::new();
    let answer = daemon.json("startScenarioRun", &start(&scenario("  - fly_away"))).await;

    assert_eq!(answer["run"], Value::Null);
    assert_eq!(answer["diagnostics"][0]["code"], "unknownTool");
    assert_eq!(daemon.count(FakeSessionStage::Create), 0);
}

#[tokio::test]
async fn a_file_runs_through_the_batchs_mapping_down_to_the_session() {
    let daemon = Daemon::without_input();
    let source = scenario("  - tap: { point: { x: 0.5, y: 0.5 } }\n    title: Middle");
    let answer = daemon.json("startScenarioRun", &start(&source)).await;

    assert_eq!(answer["run"]["verdict"], "running");
    assert_eq!(answer["run"]["steps"][0]["tool"], "tap");
    assert_eq!(answer["run"]["steps"][0]["title"], "Middle");
    assert_eq!(answer["run"]["startedBy"], json!({ "clientKind": "test", "clientName": "Ada" }));
    let run_id = answer["run"]["id"].as_str().unwrap().to_owned();
    assert!(answer["runDirectory"].as_str().unwrap().ends_with(&run_id));

    let run = finished(&daemon, &run_id).await;
    // This fake Session has no input: the step reached it and carries the Session's own code.
    assert_eq!(run.steps[0].code.as_deref(), Some(TrailErrorCode::CapabilityUnavailable.as_str()));
    assert_eq!(run.steps[0].summary, "tap 0.5,0.5");

    for selector in [json!({ "runId": run_id }), json!({ "deviceId": DEVICE })] {
        let read = daemon.json("readScenarioRun", &selector).await;
        assert_eq!(read["run"]["verdict"], "failed");
        let cancelled = daemon.json("cancelScenarioRun", &selector).await;
        assert_eq!(cancelled["run"]["id"], run_id.as_str());
    }
}

#[tokio::test]
async fn a_scenario_that_erases_app_data_starts_on_a_simulator_without_a_confirmation() {
    let daemon = Daemon::new();
    let source = scenario("  - erase_app: { operation: clear_data }");
    let answer = daemon.json("startScenarioRun", &start(&source)).await;

    assert_eq!(answer["run"]["error"], Value::Null);
    finished(&daemon, answer["run"]["id"].as_str().unwrap()).await;
}

#[tokio::test]
async fn a_running_scenario_keeps_its_device_when_another_client_requests_replacement() {
    let daemon = Daemon::new();
    let input = daemon.adapter.barrier(FakeSessionStage::Input);
    input.close();
    let answer =
        daemon.json("startScenarioRun", &start(&scenario("  - go_home: { completion: { mode: dispatch } }"))).await;
    let run_id = answer["run"]["id"].as_str().unwrap();
    input.wait_for_arrivals(1).await;
    let error = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    input.open();
    let run = finished(&daemon, run_id).await;
    assert!(run.steps[0].code.is_none());
    assert_eq!(daemon.count(FakeSessionStage::Input), 1);
}

#[tokio::test]
async fn releasing_control_while_the_session_still_opens_keeps_the_scenario_from_running() {
    let daemon = Daemon::new();
    let creation = daemon.adapter.barrier(FakeSessionStage::Create);
    creation.close();
    let device_id = DeviceId::parse(DEVICE).unwrap();
    let request = start(&scenario("  - go_home"));

    let release = async {
        creation.wait_for_arrivals(1).await;
        let busy = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
        assert_eq!(busy.detail_value("reason"), Some("daemon_busy"));
        daemon.application.release_device_control(&device_id).await.unwrap();
        creation.open();
    };
    let (refused, ()) = tokio::join!(daemon.refusal("startScenarioRun", &request), release);

    assert_eq!(refused.code, TrailErrorCode::Cancelled);
    assert_eq!(daemon.application.scenario_run_states().latest(&device_id), None);
}

#[tokio::test]
async fn a_run_is_named_by_exactly_one_of_its_id_and_its_device() {
    let daemon = Daemon::new();
    for selector in [json!({}), json!({ "runId": "x", "deviceId": DEVICE })] {
        let refused = daemon.refusal("readScenarioRun", &selector).await;
        assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    }
    let unknown = daemon.refusal("readScenarioRun", &json!({ "runId": "../x" })).await;
    assert_eq!(unknown.message, "A Run id is a lowercase UUID.");
}

#[tokio::test]
async fn a_paired_device_never_names_a_run_by_id_and_gets_no_directory() {
    let daemon = Daemon::without_input();
    let answer = daemon.json("startScenarioRun", &start(&scenario("  - go_home"))).await;
    let run_id = answer["run"]["id"].as_str().unwrap().to_owned();
    finished(&daemon, &run_id).await;

    match daemon.serve_remote("cancelScenarioRun", &json!({ "runId": run_id })).await {
        Err(OperationFailure::Trail(error)) => assert_eq!(error.code, TrailErrorCode::Forbidden),
        other => panic!("expected a refusal, got {other:?}"),
    }
    let cancelled = body(daemon.serve_remote("cancelScenarioRun", &json!({ "deviceId": DEVICE })).await.unwrap());
    assert_eq!(cancelled["run"]["id"], run_id.as_str());
    assert_eq!(cancelled["runDirectory"], Value::Null);
}

#[tokio::test]
async fn the_schema_is_served_as_the_contracts_object() {
    let daemon = Daemon::new();
    let schema = daemon.json("getScenarioSchema", &json!({})).await;
    assert_eq!(schema["required"], json!(["name", "app", "steps"]));
}
