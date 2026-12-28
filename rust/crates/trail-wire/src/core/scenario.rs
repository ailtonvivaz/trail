//! Wire shapes of the Scenario routes and the `scenarioRun` topic.

use std::collections::BTreeMap;
use std::path::Path;

use serde_json::Value;
use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_session::ActionPlan;
use trail_tool_calls::ToolCallObject;
use trail_workspace::{
    Scenario, ScenarioDiagnosticCode, ScenarioDiagnosticLimitKind, ScenarioRun, ScenarioRunStep,
    ScenarioRunStepVerdict, ScenarioRunVerdict, ScenarioSchema, ScenarioValidationFailure,
};

use crate::core::action_batch::{ActionPlanClient, action_plan_steps, tool_call_refusal};
use crate::core::devices::client_kind;
use crate::core::mapping::{clamped, device_platform_wire, same_variants, wire_date};
use crate::core::metadata::metadata;

same_variants!(fn diagnostic_code(ScenarioDiagnosticCode) -> api::ScenarioDiagnosticCode {
    Syntax, DuplicateKey, UnknownKey, UnknownTool, MissingTool, MultipleTools, MissingKey, InvalidValue,
    UndeclaredVariable, TooLarge,
});
same_variants!(fn limit_kind(ScenarioDiagnosticLimitKind) -> api::ScenarioLimitKind {
    FileSize, Nesting, Aliases, Text, Nodes, Steps, Variables,
});
same_variants!(fn run_verdict(ScenarioRunVerdict) -> api::ScenarioRunVerdict { Running, Passed, Failed, Cancelled });
same_variants!(fn step_verdict(ScenarioRunStepVerdict) -> api::ScenarioRunStepVerdict {
    Pending, Running, Passed, Failed, Skipped,
});

pub fn scenario_diagnostics(failure: &ScenarioValidationFailure) -> Vec<api::ScenarioDiagnostic> {
    failure
        .diagnostics
        .iter()
        .map(|diagnostic| api::ScenarioDiagnostic {
            line: clamped(diagnostic.position.line),
            column: clamped(diagnostic.position.column),
            path: diagnostic.path.clone(),
            code: diagnostic_code(diagnostic.code),
            message: diagnostic.message.clone(),
            limit: diagnostic
                .limit
                .map(|limit| api::ScenarioLimit { kind: limit_kind(limit.kind), maximum: clamped(limit.maximum) }),
        })
        .collect()
}

/// The arguments as the contract's free-form object.
fn arguments(arguments: &ToolCallObject) -> TrailResult<BTreeMap<String, Value>> {
    arguments
        .iter()
        .map(|(key, value)| serde_json::to_value(value).map(|value| (key.clone(), value)))
        .collect::<Result<_, _>>()
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "A step's arguments are not JSON."))
}

fn summary(scenario: &Scenario) -> TrailResult<api::ScenarioSummary> {
    let variables = scenario
        .vars
        .iter()
        .map(|variable| api::ScenarioVariable {
            name: variable.name.clone(),
            required: variable.default_value.is_none(),
            secret: variable.secret,
            has_default: Some(variable.default_value.is_some()),
            default_value: variable.default_value.clone().filter(|_| !variable.secret),
        })
        .collect();
    let step_calls = scenario
        .steps
        .iter()
        .enumerate()
        .map(|(index, step)| {
            Ok(api::ScenarioStepCall {
                index: clamped(index),
                title: step.title.clone(),
                tool: step.tool.clone(),
                summary: step.summary.clone(),
                arguments: arguments(&step.arguments())?,
                source: step.source.clone(),
                line: step.position.map(|position| clamped(position.line)),
                column: step.position.map(|position| clamped(position.column)),
            })
        })
        .collect::<TrailResult<_>>()?;
    Ok(api::ScenarioSummary {
        name: scenario.name.clone(),
        app: scenario.app.clone(),
        platform: scenario.platform.map(device_platform_wire),
        steps: clamped(scenario.steps.len()),
        erases_data_for: Some(scenario.erases_data_for()),
        variables,
        step_calls: Some(step_calls),
    })
}

pub fn scenario_validation(
    result: &Result<Scenario, ScenarioValidationFailure>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScenarioValidationResponse> {
    let (diagnostics, summary) = match result {
        Ok(scenario) => (Vec::new(), Some(summary(scenario)?)),
        Err(failure) => (scenario_diagnostics(failure), None),
    };
    Ok(api::ScenarioValidationResponse {
        valid: result.is_ok(),
        diagnostics,
        summary,
        metadata: metadata(correlation_id, version),
    })
}

/// `directory` is for a client on this Mac: the topic and a paired device go without it.
pub fn scenario_run_response(
    run: &ScenarioRun,
    directory: Option<&Path>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScenarioRunResponse> {
    Ok(api::ScenarioRunResponse {
        run: scenario_run(run)?,
        run_directory: directory.map(|directory| directory.display().to_string()),
        metadata: metadata(correlation_id, version),
    })
}

pub fn scenario_run(run: &ScenarioRun) -> TrailResult<api::ScenarioRun> {
    Ok(api::ScenarioRun {
        id: run.id.clone(),
        scenario: api::ScenarioRunScenario {
            name: run.scenario.name.clone(),
            file_name: run.scenario.file_name.clone(),
            sha256: run.scenario.sha256.clone(),
        },
        device: api::ScenarioRunDevice {
            id: run.device.id.clone(),
            platform: device_platform_wire(run.device.platform),
            name: run.device.name.clone(),
        },
        app: run.app.clone(),
        started_by: run.started_by.as_ref().map(|starter| api::ScenarioRunStarter {
            client_kind: client_kind(starter.client_kind),
            client_name: starter.client_name.clone(),
        }),
        started_at: wire_date(run.started_at),
        finished_at: run.finished_at.map(wire_date),
        verdict: run_verdict(run.verdict),
        error: run
            .error
            .as_ref()
            .map(|error| api::ScenarioRunFailure { code: error.code.clone(), message: error.message.clone() }),
        // Recorded in run.json only: a field of the shared `scenarioRun` payload would break older
        // Trail Mobile apps.
        evidence_mode: None,
        steps: run.steps.iter().map(run_step).collect::<TrailResult<_>>()?,
    })
}

fn run_step(step: &ScenarioRunStep) -> TrailResult<api::ScenarioRunStep> {
    Ok(api::ScenarioRunStep {
        index: clamped(step.index),
        title: step.title.clone(),
        tool: step.tool.clone(),
        summary: step.summary.clone(),
        arguments: step.arguments.as_ref().map(arguments).transpose()?,
        source: step.source.clone(),
        line: step.line.map(clamped),
        column: step.column.map(clamped),
        verdict: step_verdict(step.verdict),
        code: step.code.clone(),
        message: step.message.clone(),
        duration_milliseconds: step.duration_milliseconds.map(clamped),
        effect_uncertain: step.effect_uncertain,
        resolved: step.resolved.map(|resolved| api::ScenarioRunStepResolved {
            point: resolved.point.map(|point| api::NormalizedPoint { x: point.x, y: point.y }),
            frame_in_screen_points: resolved.frame_in_screen_points.map(|frame| api::ScreenRect {
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
            }),
        }),
        evidence: step.evidence.as_ref().map(|evidence| api::ScenarioRunStepEvidence {
            screenshot: evidence.screenshot.clone(),
            snapshot: evidence.snapshot.clone(),
            error: evidence.error.clone(),
        }),
    })
}

/// The Scenario's steps with the Run's values, each mapped like its own call.
pub fn scenario_plan(
    scenario: &Scenario,
    values: &BTreeMap<String, String>,
    client: ActionPlanClient,
) -> TrailResult<ActionPlan> {
    let decoded = scenario.decoded_steps(values).map_err(|error| tool_call_refusal(&error))?;
    Ok(ActionPlan::new(action_plan_steps(&decoded, client)?))
}

/// The schema document as the contract's free-form object.
pub fn scenario_schema() -> TrailResult<api::ScenarioSchemaResponse> {
    serde_json::from_value(ScenarioSchema::document())
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The Scenario schema is not an object."))
}
