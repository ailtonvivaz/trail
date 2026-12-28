//! Scenarios: checking a file, running it and reading or ending its Run.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{ScenarioRunSelector, ScenarioRunStart};
use trail_wire::ActionPlanClient;
use trail_workspace::{ScenarioEvidenceMode, ScenarioParser};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "validateScenario" => validate,
    "startScenarioRun" => start,
    "readScenarioRun" => read,
    "cancelScenarioRun" => cancel,
    "getScenarioSchema" => schema,
}

async fn validate(call: Call) -> OperationResult {
    let request: api::ScenarioValidationRequest = call.body()?;
    OperationReply::json(&trail_wire::scenario_validation(
        &ScenarioParser::parse(&request.source),
        call.correlation_id(),
        call.version(),
    )?)
}

/// Validates and starts a Run. An invalid file starts nothing and answers its diagnostics.
async fn start(call: Call) -> OperationResult {
    let request: api::ScenarioRunStartRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "scenario.run")
        .await?;
    call.application().require_admission()?;
    let mut response = api::ScenarioRunStartResponse {
        diagnostics: Vec::new(),
        run: None,
        run_directory: None,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    };
    match ScenarioParser::parse(&request.source) {
        Err(failure) => response.diagnostics = trail_wire::scenario_diagnostics(&failure),
        Ok(scenario) => {
            let client = ActionPlanClient {
                device_id: device_id.as_str(),
                kind: request.client_kind,
                instance_id: &request.client_instance_id,
            };
            let start = ScenarioRunStart {
                scenario,
                source: request.source,
                file_name: request.file_name,
                environment: request.env,
                evidence: match request.evidence.unwrap_or(api::ScenarioEvidenceMode::Failure) {
                    api::ScenarioEvidenceMode::Failure => ScenarioEvidenceMode::Failure,
                    api::ScenarioEvidenceMode::All => ScenarioEvidenceMode::All,
                },
            };
            let run = call.application().start_scenario_run(start, &device_id, owner, client).await?;
            response.run_directory = Some(call.application().scenario_run_directory(&run.id).display().to_string());
            response.run = Some(trail_wire::scenario_run(&run)?);
        }
    }
    OperationReply::json(&response)
}

async fn selector(call: &Call, request: api::ScenarioRunQueryRequest) -> TrailResult<ScenarioRunSelector> {
    // A paired device acts on the device it mirrors: by its id, a Run of any time would answer.
    if call.through_remote() && request.run_id.is_some() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "The request is not allowed.")
            .detail("reason", "remote_run_id_forbidden"));
    }
    match (request.run_id, request.device_id) {
        (Some(run_id), None) => Ok(ScenarioRunSelector::Run(run_id)),
        (None, Some(device_id)) => Ok(ScenarioRunSelector::Device(call.device(&device_id).await?)),
        _ => {
            Err(TrailError::new(TrailErrorCode::InvalidArgument, "Name the Run by runId or by deviceId, exactly one."))
        }
    }
}

async fn read(call: Call) -> OperationResult {
    let request: api::ScenarioRunQueryRequest = call.body()?;
    let selector = selector(&call, request).await?;
    let run = call.application().read_scenario_run(&selector)?;
    OperationReply::json(&trail_wire::scenario_run_response(
        &run,
        Some(&call.application().scenario_run_directory(&run.id)),
        call.correlation_id(),
        call.version(),
    )?)
}

async fn cancel(call: Call) -> OperationResult {
    let request: api::ScenarioRunQueryRequest = call.body()?;
    let selector = selector(&call, request).await?;
    let run = call.application().cancel_scenario_run(&selector).await?;
    let directory = (!call.through_remote()).then(|| call.application().scenario_run_directory(&run.id));
    OperationReply::json(&trail_wire::scenario_run_response(
        &run,
        directory.as_deref(),
        call.correlation_id(),
        call.version(),
    )?)
}

async fn schema(_: Call) -> OperationResult {
    OperationReply::json(&trail_wire::scenario_schema()?)
}
