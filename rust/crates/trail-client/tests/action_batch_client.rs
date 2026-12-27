//! Action batches as the client reads and sends them, and where their `${NAME}` values come from.

use crate::support;

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};
use support::{FakeDaemon, metadata};
use trail_client::{
    Surface, TrailActionBatchStep, TrailActionBatchVariables, TrailClientError, TrailClientErrorCode as Code,
};
use trail_client_models::{
    ActionBatchBrief, PerceptionFormat, Timestamp, TrailActionBatchDetail, TrailActionBatchResult,
    TrailActionBatchStepResult, TrailActionBatchStepVerdict as StepVerdict, TrailActionBatchVerdict,
};

const BATCH: &str = "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a";
const DEVICE: &str = "ios-simulator:DEVICE";

fn wire_result() -> Value {
    json!({
        "batchId": BATCH,
        "deviceId": DEVICE,
        "verdict": "failed",
        "startedAt": "2027-01-15T08:00:00Z",
        "finishedAt": "2027-01-15T08:00:02Z",
        "stoppedAt": 1,
        "steps": [
            {
                "index": 0,
                "tool": "fill",
                "summary": "fill @e3",
                "verdict": "passed",
                "durationMilliseconds": 420,
            },
            {
                "index": 1,
                "tool": "tap",
                "summary": "tap \"Save\"",
                "verdict": "failed",
                "code": "target_not_found",
                "message": "No element matched.",
                "durationMilliseconds": 10_000,
                "effectUncertain": false,
            },
            { "index": 2, "tool": "wait_for_settled", "summary": "wait_for_settled", "verdict": "skipped" },
        ],
    })
}

fn mapped_result() -> TrailActionBatchResult {
    TrailActionBatchResult::try_from(serde_json::from_value::<trail_api::ActionBatchResult>(wire_result()).unwrap())
        .unwrap()
}

fn step_result(index: i64, tool: &str, summary: &str, verdict: StepVerdict) -> TrailActionBatchStepResult {
    TrailActionBatchStepResult {
        index,
        title: None,
        tool: tool.to_owned(),
        summary: summary.to_owned(),
        verdict,
        code: None,
        message: None,
        duration_milliseconds: None,
        effect_uncertain: None,
        note: None,
    }
}

#[test]
fn a_wire_result_maps_to_the_clients_result_step_by_step() {
    let filled = TrailActionBatchStepResult {
        duration_milliseconds: Some(420),
        ..step_result(0, "fill", "fill @e3", StepVerdict::Passed)
    };
    let tapped = TrailActionBatchStepResult {
        code: Some("target_not_found".to_owned()),
        message: Some("No element matched.".to_owned()),
        duration_milliseconds: Some(10_000),
        effect_uncertain: Some(false),
        ..step_result(1, "tap", "tap \"Save\"", StepVerdict::Failed)
    };
    assert_eq!(
        mapped_result(),
        TrailActionBatchResult {
            batch_id: BATCH.to_owned(),
            device_id: DEVICE.to_owned(),
            verdict: TrailActionBatchVerdict::Failed,
            started_at: Timestamp::parse("2027-01-15T08:00:00Z").unwrap(),
            finished_at: Timestamp::parse("2027-01-15T08:00:02Z"),
            stopped_at: Some(1),
            steps: vec![filled, tapped, step_result(2, "wait_for_settled", "wait_for_settled", StepVerdict::Skipped)],
            synchronization: None,
        }
    );
}

fn keys(value: &Value) -> BTreeSet<&str> {
    value.as_object().unwrap().keys().map(String::as_str).collect()
}

#[test]
fn the_brief_lists_the_steps_that_ran_counts_the_skipped_ones_and_counts_the_stop_from_one() {
    let brief = serde_json::to_value(ActionBatchBrief::new(&mapped_result(), PerceptionFormat::Compact)).unwrap();

    assert_eq!(brief["batchId"], json!(BATCH));
    assert_eq!(brief["verdict"], json!("failed"));
    assert_eq!(brief["stoppedAt"], json!(2));
    assert_eq!(brief["skipped"], json!(1));
    assert_eq!(brief.get("screen"), None);
    let steps = brief["steps"].as_array().unwrap();
    assert_eq!(steps.len(), 2);
    assert_eq!(keys(&steps[0]), BTreeSet::from(["summary", "verdict"]));
    assert_eq!(keys(&steps[1]), BTreeSet::from(["summary", "verdict", "code", "message"]));
}

#[test]
fn a_steps_detail_keeps_the_keys_of_its_own_call() {
    let step = json!({ "index": 0, "applicationOperation": "launch", "applicationId": "com.example.app" });
    let wire: trail_api::ActionBatchDetail =
        serde_json::from_value(json!({ "result": wire_result(), "steps": [step.clone()] })).unwrap();

    let detail = TrailActionBatchDetail::try_from(wire).unwrap();

    assert_eq!(detail.steps, [step]);
}

#[tokio::test]
async fn a_step_goes_on_the_wire_as_the_same_json_object() {
    let daemon = FakeDaemon::start(|_, _| (200, json!({ "result": wire_result(), "metadata": metadata() }))).await;
    let (client, _) = daemon.client();
    let step: TrailActionBatchStep = BTreeMap::from([
        ("fill".to_owned(), json!({ "query": "@e3", "text": "${EMAIL}" })),
        ("title".to_owned(), json!("Email")),
    ]);

    client.run_action_batch(DEVICE, std::slice::from_ref(&step), &BTreeMap::new(), BATCH, false).await.unwrap();

    let sent: TrailActionBatchStep = serde_json::from_value(daemon.last_body()["steps"][0].clone()).unwrap();
    assert_eq!(sent, step);
}

fn step(tool: &str, arguments: Value) -> TrailActionBatchStep {
    BTreeMap::from([(tool.to_owned(), arguments)])
}

fn login_steps() -> [TrailActionBatchStep; 2] {
    [
        step("fill", json!({ "query": "login.email", "text": "${EMAIL}" })),
        step("fill", json!({ "query": "login.password", "text": "${PASSWORD}" })),
    ]
}

fn values(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect()
}

fn resolve(
    steps: &[TrailActionBatchStep],
    explicit: &[(&str, &str)],
    environment: &[(&str, &str)],
) -> Result<BTreeMap<String, String>, TrailClientError> {
    let environment = values(environment);
    TrailActionBatchVariables::resolve(steps, &values(explicit), &|name| environment.get(name).cloned())
}

fn refusal(message: &str, details: &[(&str, &str)]) -> TrailClientError {
    details
        .iter()
        .fold(TrailClientError::new(Code::InvalidArgument, message), |error, (key, value)| error.detail(*key, *value))
}

#[test]
fn explicit_values_win_over_prefixed_ones_and_nothing_else_is_read() {
    let resolved = resolve(
        &login_steps(),
        &[("EMAIL", "ada-login")],
        &[("TRAIL_VAR_EMAIL", "grace-login"), ("TRAIL_VAR_PASSWORD", "hunter2"), ("GITHUB_TOKEN", "never-read")],
    );
    assert_eq!(resolved.unwrap(), values(&[("EMAIL", "ada-login"), ("PASSWORD", "hunter2")]));
}

#[test]
fn a_name_set_only_without_the_prefix_has_no_value() {
    let error = resolve(&login_steps(), &[("EMAIL", "ada-login")], &[("PASSWORD", "hunter2")]).unwrap_err();
    assert_eq!(
        error,
        refusal("No value for ${PASSWORD}. Set TRAIL_VAR_PASSWORD in the environment.", &[("variable", "PASSWORD")])
    );
}

#[test]
fn a_variable_outside_text_and_query_is_refused_so_its_value_cannot_leave_in_launch_arguments() {
    let launch = step("launch_app", json!({ "applicationId": "com.example.app", "arguments": ["${PASSWORD}"] }));
    let error = resolve(&[launch], &[], &[("TRAIL_VAR_PASSWORD", "hunter2")]).unwrap_err();
    assert_eq!(
        error,
        refusal(
            "Step 1 (launch_app): ${PASSWORD} goes only in text or query, never in arguments.",
            &[("step", "1"), ("field", "arguments")]
        )
    );
}

#[test]
fn a_batch_that_opens_a_url_cannot_use_a_variable() {
    let steps = [
        step("open_url", json!({ "url": "https://example.com/login" })),
        step("type_text", json!({ "text": "${PASSWORD}" })),
    ];
    let error = resolve(&steps, &[], &[("TRAIL_VAR_PASSWORD", "hunter2")]).unwrap_err();
    assert_eq!(
        error,
        refusal(
            "Step 1 (open_url): a batch that opens a URL cannot use ${NAME}; open it in its own call first.",
            &[("step", "1"), ("tool", "open_url")]
        )
    );
}

#[test]
fn a_batch_refusal_reaches_an_agent_with_its_step_tool_and_argument() {
    let error = refusal("Step 2 (tap): Unknown argument speed.", &[("step", "2"), ("tool", "tap"), ("field", "speed")]);
    assert_eq!(error.guidance(&Surface::MCP).as_deref(), Some("Step 2 (tap): Unknown argument speed. Nothing ran."));
}
