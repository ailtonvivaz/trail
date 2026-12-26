//! `trail batch` and `trail assert`.

#[macro_use]
mod support;

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, run};
use tokio::sync::Notify;
use trail_cli::environment::{BatchEnvironment, DaemonEnvironment};
use trail_client::{TrailCallConfirmation, TrailClientResult};
use trail_client_models::{
    ElementQuery, ElementQuerySource, ElementWaitCondition, ElementWaitUntil, SynchronizationResult, Timestamp,
    TrailActionBatchResult, TrailActionBatchStep, TrailActionBatchStepResult, TrailActionBatchStepVerdict,
    TrailActionBatchVerdict, TrailElementAssertion,
};

#[derive(Debug, Clone)]
struct Sent {
    device_id: String,
    steps: Vec<TrailActionBatchStep>,
    secrets: BTreeMap<String, String>,
    confirmed: bool,
}

#[derive(Default)]
struct Fake {
    harness: Harness,
    /// The verdict a run ends with; `None` runs until the command cancels it.
    verdict: Option<TrailActionBatchVerdict>,
    sent: Mutex<Option<Sent>>,
    started: Mutex<Option<String>>,
    cancelled: Mutex<Option<String>>,
    condition: Mutex<Option<ElementWaitCondition>>,
}

impl Fake {
    fn new(verdict: Option<TrailActionBatchVerdict>) -> Self {
        Self { harness: Harness::new(), verdict, ..Self::default() }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

fn step(
    index: i64,
    tool: &str,
    summary: &str,
    verdict: TrailActionBatchStepVerdict,
    code: Option<&str>,
) -> TrailActionBatchStepResult {
    TrailActionBatchStepResult {
        index,
        title: None,
        tool: tool.to_owned(),
        summary: summary.to_owned(),
        verdict,
        code: code.map(str::to_owned),
        message: None,
        duration_milliseconds: None,
        effect_uncertain: None,
        note: None,
    }
}

fn result(verdict: TrailActionBatchVerdict, batch_id: &str) -> TrailActionBatchResult {
    let passed = verdict == TrailActionBatchVerdict::Passed;
    let (last, code) = if passed {
        (TrailActionBatchStepVerdict::Passed, None)
    } else {
        (TrailActionBatchStepVerdict::Failed, Some("target_not_found"))
    };
    TrailActionBatchResult {
        batch_id: batch_id.to_owned(),
        device_id: "ios:one".to_owned(),
        verdict,
        started_at: Timestamp::from_unix_seconds(1_800_000_000).unwrap(),
        finished_at: None,
        stopped_at: (!passed).then_some(1),
        steps: vec![
            step(0, "fill", "fill @e3", TrailActionBatchStepVerdict::Passed, None),
            step(1, "tap", "tap \"Save\"", last, code),
        ],
        synchronization: None,
    }
}

#[async_trait]
impl BatchEnvironment for Fake {
    async fn run_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
    ) -> TrailClientResult<TrailActionBatchResult> {
        *locked(&self.sent) = Some(Sent {
            device_id: device_id.to_owned(),
            steps: steps.to_vec(),
            secrets: secrets.clone(),
            confirmed: TrailCallConfirmation::is_confirmed(),
        });
        *locked(&self.started) = Some(batch_id.to_owned());
        match self.verdict {
            Some(verdict) => Ok(result(verdict, batch_id)),
            None => {
                if let Some(interrupt) = &self.harness.interrupt {
                    interrupt.notify_one();
                }
                std::future::pending().await
            }
        }
    }

    async fn cancel_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchResult> {
        *locked(&self.cancelled) = Some(batch_id.to_owned());
        Ok(result(TrailActionBatchVerdict::Cancelled, batch_id))
    }

    async fn assert_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        condition: ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: u64,
    ) -> TrailClientResult<TrailElementAssertion> {
        *locked(&self.condition) = Some(condition);
        let synchronization: SynchronizationResult = serde_json::from_value(json!({
            "mode": "element",
            "signal": "semantic",
            "terminal": "timedOut",
            "changed": false,
            "observationCount": 3,
            "timing": {"totalNanoseconds": 5_000_000_000_u64},
        }))
        .unwrap();
        Ok(TrailElementAssertion { passed: false, synchronization })
    }
}

fn file(text: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!("{}.json", uuid::Uuid::new_v4()));
    std::fs::write(&path, text).unwrap();
    path
}

#[tokio::test]
async fn a_file_of_steps_runs_as_written_with_env_winning_over_trail_var_and_confirm_passed_on() {
    let path = file(r#"{"steps": [{"fill": {"query": "@e3", "text": "${PERSON}"}}, {"tap": {"query": "Save"}}]}"#);
    let mut fake = Fake::new(Some(TrailActionBatchVerdict::Passed));
    fake.harness.variables.insert("TRAIL_VAR_PERSON".to_owned(), "Grace Hopper".to_owned());
    let path_text = path.to_str().unwrap();
    let arguments =
        ["batch", "run", path_text, "--device", "ios:one", "--env", "PERSON=Ada Lovelace", "--confirm", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let sent = locked(&fake.sent).clone().unwrap();
    assert_eq!(sent.device_id, "ios:one");
    let written = |tool: &str, value: Value| BTreeMap::from([(tool.to_owned(), value)]);
    assert_eq!(
        sent.steps,
        [written("fill", json!({"query": "@e3", "text": "${PERSON}"})), written("tap", json!({"query": "Save"})),]
    );
    assert_eq!(sent.secrets, BTreeMap::from([("PERSON".to_owned(), "Ada Lovelace".to_owned())]));
    assert!(sent.confirmed);
    assert_eq!(fake.harness.json()["command"], json!("batch.run"));
    std::fs::remove_file(path).unwrap();
}

#[tokio::test]
async fn a_failed_step_exits_2_after_printing_the_lines() {
    let path = file(r#"[{"tap": {"query": "Save"}}]"#);
    let fake = Fake::new(Some(TrailActionBatchVerdict::Failed));
    assert_eq!(run(&fake, &["batch", "run", path.to_str().unwrap(), "--device", "ios:one"]).await, 2);
    let output = fake.harness.output();
    assert!(output.contains("2. [failed] tap \"Save\" — target_not_found"), "{output}");
    std::fs::remove_file(path).unwrap();
}

#[tokio::test]
async fn ctrl_c_cancels_the_same_batch_on_the_daemon() {
    let path = file(r#"[{"tap": {"query": "Save"}}]"#);
    let mut fake = Fake::new(None);
    fake.harness.interrupt = Some(Arc::new(Notify::new()));
    assert_eq!(run(&fake, &["batch", "run", path.to_str().unwrap(), "--device", "ios:one"]).await, 2);
    let started = locked(&fake.started).clone();
    assert!(started.is_some());
    assert_eq!(*locked(&fake.cancelled), started);
    std::fs::remove_file(path).unwrap();
}

#[tokio::test]
async fn trail_assert_element_exits_2_when_the_condition_does_not_hold() {
    let fake = Fake::new(None);
    assert_eq!(run(&fake, &["assert", "element", "appears", "Welcome", "--device", "ios:one"]).await, 2);
    let query =
        ElementQuery::new(ElementQuerySource { value: Some("Welcome".to_owned()), ..Default::default() }).unwrap();
    let expected = ElementWaitCondition::new(query, ElementWaitUntil::Appears, None).unwrap();
    assert_eq!(*locked(&fake.condition), Some(expected));
}
