//! `get_biometrics`, `set_biometric_enrollment` and `respond_biometric_prompt`.

use std::collections::BTreeSet;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session, branches, operations, property_names, response_metadata, set};

const DEVICE: &str = "ios-simulator:biometrics";
const TOOLS: [&str; 3] = ["get_biometrics", "set_biometric_enrollment", "respond_biometric_prompt"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Prompt(String),
    Enrollment(String),
    SetEnrollment(String, bool),
    Respond(String, api::BiometricMatchOutcome),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn prompt_result() -> BiometricPromptResult {
    BiometricPromptResult {
        device_id: DEVICE.into(),
        session_id: "session-biometrics".into(),
        generation: 4,
        active: true,
        modality: BiometricModality::Face,
        anchor: Some(NormalizedRect { x: 0.1, y: 0.2, width: 0.3, height: 0.4 }),
        purpose: BiometricPromptPurpose::Authentication,
        metadata: response_metadata("biometrics-correlation"),
    }
}

fn enrollment_result() -> BiometricEnrollmentResult {
    BiometricEnrollmentResult {
        device_id: DEVICE.into(),
        session_id: "session-biometrics".into(),
        generation: 4,
        enrolled: true,
        sensor: Some(BiometricModality::Face),
        metadata: response_metadata("biometrics-correlation"),
    }
}

fn match_result() -> BiometricMatchResult {
    BiometricMatchResult {
        device_id: DEVICE.into(),
        session_id: "session-biometrics".into(),
        generation: 4,
        outcome: BiometricMatchOutcome::NonMatch,
        metadata: response_metadata("biometrics-correlation"),
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn detect_biometric_prompt(&self, device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        self.log.push(Invocation::Prompt(device_id.into()));
        Ok(prompt_result())
    }

    async fn biometric_enrollment(&self, device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        self.log.push(Invocation::Enrollment(device_id.into()));
        Ok(enrollment_result())
    }

    async fn set_biometric_enrollment(
        &self,
        device_id: &str,
        enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        self.log.push(Invocation::SetEnrollment(device_id.into(), enrolled));
        Ok(enrollment_result())
    }

    async fn respond_to_biometric_prompt(
        &self,
        device_id: &str,
        outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        self.log.push(Invocation::Respond(device_id.into(), outcome));
        Ok(match_result())
    }
}

#[tokio::test]
async fn dispatches_each_biometrics_operation_exactly_once() {
    let cases = [
        (
            json!({ "operation": "prompt", "deviceId": DEVICE }),
            Invocation::Prompt(DEVICE.into()),
            serde_json::to_value(prompt_result()).unwrap(),
        ),
        (
            json!({ "operation": "enrollment", "deviceId": DEVICE }),
            Invocation::Enrollment(DEVICE.into()),
            serde_json::to_value(enrollment_result()).unwrap(),
        ),
        (
            json!({ "operation": "set_enrollment", "deviceId": DEVICE, "enrolled": true }),
            Invocation::SetEnrollment(DEVICE.into(), true),
            serde_json::to_value(enrollment_result()).unwrap(),
        ),
        (
            json!({ "operation": "respond", "deviceId": DEVICE, "outcome": "non-match" }),
            Invocation::Respond(DEVICE.into(), api::BiometricMatchOutcome::NonMatch),
            serde_json::to_value(match_result()).unwrap(),
        ),
    ];
    for (arguments, invocation, expected) in cases {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), Some("ios-simulator:environment")).await;
        // The session also holds every answer to the tool's closed output schema.
        let result = session.routed(&TOOLS, arguments).await;
        assert_eq!(result.output(), &expected);
        assert_eq!(client.log.entries(), [invocation]);
    }
}

#[tokio::test]
async fn rejects_invalid_biometrics_shapes_before_dispatch() {
    let invalid = [
        json!({}),
        json!({ "operation": "scan" }),
        json!({ "operation": "prompt", "endpoint": "must-not-pass" }),
        json!({ "operation": "enrollment", "outcome": "match" }),
        json!({ "operation": "set_enrollment" }),
        json!({ "operation": "set_enrollment", "enrolled": "yes" }),
        json!({ "operation": "respond" }),
        json!({ "operation": "respond", "outcome": "cancel" }),
    ];
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in invalid {
        session.routed(&TOOLS, arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}

fn enum_words(schema: &Value) -> BTreeSet<String> {
    schema["enum"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_owned).collect()
}

#[test]
fn advertises_exact_enums_closed_variants_outputs_and_conservative_annotations() {
    let published = TOOLS.map(tool);
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    let words: BTreeSet<String> = inputs.iter().flat_map(|input| operations(input, "operation")).collect();
    assert_eq!(words, set(["enrollment", "prompt", "respond", "set_enrollment"]));
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    let respond = inputs.iter().find(|input| input["properties"]["operation"]["const"] == "respond").unwrap();
    assert_eq!(enum_words(&respond["properties"]["outcome"]), set(["match", "non-match"]));

    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    let results: Vec<Value> = outputs.iter().flat_map(branches).collect();
    assert!(results.iter().all(|result| result["additionalProperties"] == false));
    let property_sets: BTreeSet<BTreeSet<String>> = results
        .iter()
        .map(|result| {
            let mut names = property_names(result);
            names.remove("userDecision");
            names
        })
        .collect();
    let shared = ["deviceID", "sessionID", "generation", "metadata"];
    let with = |own: &[&str]| -> BTreeSet<String> { shared.iter().chain(own).map(|name| (*name).to_owned()).collect() };
    assert_eq!(
        property_sets,
        BTreeSet::from([
            with(&["active", "modality", "anchor", "purpose"]),
            with(&["enrolled", "sensor"]),
            with(&["outcome"]),
        ])
    );
    let prompt = results.iter().find(|result| result["properties"].get("active").is_some()).unwrap();
    let modalities: BTreeSet<String> = BiometricModality::ALL.iter().map(|one| one.as_str().to_owned()).collect();
    assert_eq!(enum_words(&prompt["properties"]["modality"]), modalities);
    let purposes: BTreeSet<String> = BiometricPromptPurpose::ALL.iter().map(|one| one.as_str().to_owned()).collect();
    assert_eq!(enum_words(&prompt["properties"]["purpose"]), purposes);
}
