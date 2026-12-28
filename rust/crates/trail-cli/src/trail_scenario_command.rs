use std::collections::{BTreeMap, BTreeSet};
use std::sync::Mutex;

use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::{
    TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult, TrailScenarioEnvironment,
};
use trail_client_models::{
    TrailScenarioDiagnostic, TrailScenarioEvidence, TrailScenarioRun, TrailScenarioRunResult, TrailScenarioRunSelector,
    TrailScenarioRunStep, TrailScenarioValidation,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct ScenarioCommand;

impl ScenarioCommand {
    pub fn command() -> Command {
        Command::new("scenario")
            .about("Validate, run and describe Scenario files (.trail, YAML).")
            .subcommand(ScenarioCommandValidate::command())
            .subcommand(ScenarioCommandRun::command())
            .subcommand(ScenarioCommandShow::command())
            .subcommand(ScenarioCommandCancel::command())
            .subcommand(ScenarioCommandSchema::command())
    }
}

arguments! {
    pub struct ScenarioCommandValidate {
        files: Vec<String> = Arg::argument().required().help("Scenario files."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandValidate {
    pub fn command() -> Command {
        Command::new("validate")
            .about("Check Scenario files without touching a device; errors print as file:line:column.")
            .parses::<Self>()
    }
}

arg_enum! {
    pub enum ScenarioEvidenceArgument {
        Failure = "failure",
        All = "all",
    }
}

impl From<ScenarioEvidenceArgument> for TrailScenarioEvidence {
    fn from(argument: ScenarioEvidenceArgument) -> Self {
        match argument {
            ScenarioEvidenceArgument::Failure => Self::Failure,
            ScenarioEvidenceArgument::All => Self::All,
        }
    }
}

arguments! {
    pub struct ScenarioCommandRun {
        confirmation: TrailConfirmationOptions,
        file: String = Arg::argument().help("Scenario file."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        env: Vec<String> = Arg::option().help("A variable value, NAME=value. Repeatable; wins over --env-file and the environment."),
        env_file: Option<String> = Arg::option().help("A file of NAME=value lines."),
        evidence: Option<ScenarioEvidenceArgument> = Arg::option().help("What each step records: failure (default) keeps the screen a passed step already read and a fresh screenshot and snapshot of the failed step; all captures a fresh screenshot and snapshot after every step, slower."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandRun {
    pub fn command() -> Command {
        Command::new("run")
            .about("Run a Scenario. On a physical device, erasing app data needs --confirm. Press Ctrl-C to cancel.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandShow {
        run_id: Option<String> = Arg::argument().help("Run id. Without it, the device's Run."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandShow {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a Run: the one on the device now (or the last one there), or any Run by id.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandCancel {
        run_id: Option<String> = Arg::argument().help("Run id. Without it, the device's Run."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandCancel {
    pub fn command() -> Command {
        Command::new("cancel")
            .about("Cancel the Run on the device, whoever started it, or a Run by id.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandSchema {
        output: Option<String> = Arg::option().help("Write the schema to this file instead of standard output."),
        force: bool = Arg::flag().help("Replace --output when it exists."),
    }
}

impl ScenarioCommandSchema {
    pub fn command() -> Command {
        Command::new("schema")
            .about("Print the JSON Schema of Scenario files (for editors: yaml-language-server).")
            .parses::<Self>()
    }
}

/// Exit codes: 0 valid/passed, 1 the command failed, 2 the file is invalid or the Run failed
/// (output already printed), as `trail wait` does for a condition that did not hold.
const NOT_PASSED_EXIT_CODE: i32 = 2;

fn not_passed(passed: bool) -> Result<(), CommandFailure> {
    if passed { Ok(()) } else { Err(CommandFailure::Exit(NOT_PASSED_EXIT_CODE)) }
}

#[derive(Serialize)]
struct ScenarioValidationOutput<'a> {
    file: &'a str,
    result: TrailScenarioValidation,
}

fn diagnostics_text(diagnostics: &[TrailScenarioDiagnostic], file: &str) -> String {
    diagnostics.iter().map(|diagnostic| diagnostic.formatted(file)).collect::<Vec<_>>().join("\n")
}

/// Prints each step once, when it reaches its verdict: `\u{2713} 3 tap value "Salvar"  412 ms`.
#[derive(Default)]
struct ScenarioStepPrinter {
    printed: Mutex<BTreeSet<i64>>,
}

impl ScenarioStepPrinter {
    fn new_lines(&self, run: &TrailScenarioRun) -> Vec<String> {
        let mut printed = self.printed.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        run.steps
            .iter()
            .filter(|step| {
                matches!(step.verdict.as_str(), "passed" | "failed" | "skipped") && printed.insert(step.index)
            })
            .map(step_line)
            .collect()
    }
}

fn step_line(step: &TrailScenarioRunStep) -> String {
    let mark = match step.verdict.as_str() {
        "passed" => "\u{2713}",
        "failed" => "\u{2717}",
        _ => "\u{2013}",
    };
    let title = step.title.as_deref().unwrap_or(&step.summary);
    let mut text = format!("{mark} {} {title}", step.index + 1);
    if let Some(duration) = step.duration_milliseconds {
        text += &format!("  {duration} ms");
    }
    if step.verdict == "failed" {
        let place = step.line.map(|line| format!(" (line {line})")).unwrap_or_default();
        let code = step.code.as_deref().unwrap_or("failed");
        text += &format!("\n    {code}{place}: {}", step.message.as_deref().unwrap_or_default());
    }
    text
}

fn run_summary(result: &TrailScenarioRunResult) -> String {
    let run = &result.run;
    let count = |verdict: &str| run.steps.iter().filter(|step| step.verdict == verdict).count();
    let mut text = format!(
        "{} {}: {} passed, {} failed, {} skipped",
        run.verdict.to_uppercase(),
        run.scenario.name,
        count("passed"),
        count("failed"),
        count("skipped")
    );
    if let Some(error) = &run.error {
        text += &format!("\n{}: {}", error.code, error.message);
    }
    if let Some(directory) = &result.run_directory {
        text += &format!("\nRun: {directory}");
    }
    text
}

#[async_trait]
impl TrailRun for ScenarioCommandValidate {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "scenario.validate";
        let output = TrailCommandOutput::new(environment);
        let mut all_valid = true;
        let outcome: Operation = async {
            if self.files.is_empty() {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "Pass at least one Scenario file.",
                )
                .into());
            }
            let mut results = Vec::new();
            let mut human = Vec::new();
            for file in &self.files {
                let source = read_text_file(file, environment)?;
                let result = environment.scenario().validate_scenario(&source, file).await?;
                results.push(ScenarioValidationOutput { file, result: result.brief() });
                if result.valid {
                    let steps = result.summary.as_ref().map_or(0, |summary| summary.steps);
                    human.push(format!("{file}: valid ({steps} steps){}", result.erasure_warning()));
                } else {
                    all_valid = false;
                    human.extend(result.diagnostics.iter().map(|diagnostic| diagnostic.formatted(file)));
                }
            }
            output.success(COMMAND, &results, self.json, &human.join("\n"))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)?;
        not_passed(all_valid)
    }
}

/// The values of the file's variables: flags win over the env file, which wins over the process
/// environment.
fn scenario_values(
    command: &ScenarioCommandRun,
    variables: &[trail_client_models::TrailScenarioVariable],
    environment: &dyn CommandEnvironment,
) -> TrailClientResult<BTreeMap<String, String>> {
    let mut explicit = BTreeMap::new();
    for assignment in &command.env {
        let (name, value) = TrailScenarioEnvironment::parse_assignment(assignment)?;
        explicit.insert(name, value);
    }
    let env_file = command.env_file.as_deref().map(|path| read_text_file(path, environment)).transpose()?;
    let process: BTreeMap<String, String> = variables
        .iter()
        .filter_map(|variable| Some((variable.name.clone(), environment.variable(&variable.name)?)))
        .collect();
    TrailScenarioEnvironment::gather(variables, &explicit, env_file.as_deref(), &process)
}

#[async_trait]
impl TrailRun for ScenarioCommandRun {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "scenario.run";
        let output = TrailCommandOutput::new(environment);
        let mut passed = true;
        let outcome: Operation = async {
            let source = read_text_file(&self.file, environment)?;
            let validation = environment.scenario().validate_scenario(&source, &self.file).await?;
            let Some(summary) = validation.summary.as_ref().filter(|_| validation.valid) else {
                passed = false;
                let human = diagnostics_text(&validation.diagnostics, &self.file);
                let payload = ScenarioValidationOutput { file: &self.file, result: validation.brief() };
                return output.success(COMMAND, &payload, self.json, &human);
            };
            let values = scenario_values(&self, &summary.variables, environment)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let started = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.scenario().start_scenario(
                    &selected,
                    &source,
                    &self.file,
                    &values,
                    self.evidence.map_or_else(TrailScenarioEvidence::default, Into::into),
                ),
            )
            .await?;
            let Some(run) = &started.run else {
                passed = false;
                let human = diagnostics_text(&started.diagnostics, &self.file);
                return output.success(COMMAND, &started, self.json, &human);
            };
            if !self.json {
                environment.write_standard_error(&format!(
                    "Running {} ({}) on {} ({} steps)\n",
                    run.scenario.name,
                    run.id,
                    run.device.name.as_deref().unwrap_or(&run.device.id),
                    run.steps.len()
                ));
            }
            let printer = ScenarioStepPrinter::default();
            let progress = |result: TrailScenarioRunResult| {
                if self.json {
                    return;
                }
                for line in printer.new_lines(&result.run) {
                    environment.write_standard_error(&format!("{line}\n"));
                }
            };
            let followed = tokio::select! {
                biased;
                followed = environment.scenario().follow_scenario(&run.device.id, &run.id, &progress) => {
                    Some(followed?)
                }
                () = environment.wait_for_interrupt() => None,
            };
            let last = match followed {
                Some(last) => last,
                // Ctrl-C: the Run belongs to the daemon; cancel it and report where it stopped.
                None => environment.scenario().cancel_scenario(TrailScenarioRunSelector::Run(run.id.clone())).await?,
            };
            passed = last.run.passed();
            output.success(COMMAND, &last.brief(), self.json, &run_summary(&last))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)?;
        not_passed(passed)
    }
}

/// The Run a subcommand acts on: the id when given, else the one on the selected device.
fn select_run(
    run_id: Option<&str>,
    device: Option<&str>,
    environment: &dyn CommandEnvironment,
) -> TrailClientResult<TrailScenarioRunSelector> {
    if let Some(run_id) = run_id {
        if device.is_some() {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Pass a Run id or --device, not both.",
            ));
        }
        return Ok(TrailScenarioRunSelector::Run(run_id.to_owned()));
    }
    Ok(TrailScenarioRunSelector::Device(select_device(device, environment)?))
}

#[async_trait]
impl TrailRun for ScenarioCommandShow {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "scenario.show";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selector = select_run(self.run_id.as_deref(), self.device.as_deref(), environment)?;
            let result = environment.scenario().read_scenario(selector).await?;
            let mut lines = ScenarioStepPrinter::default().new_lines(&result.run);
            lines.push(run_summary(&result));
            output.success(COMMAND, &result.brief(), self.json, &lines.join("\n"))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScenarioCommandCancel {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "scenario.cancel";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selector = select_run(self.run_id.as_deref(), self.device.as_deref(), environment)?;
            let result = environment.scenario().cancel_scenario(selector).await?;
            output.success(COMMAND, &result.brief(), self.json, &run_summary(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScenarioCommandSchema {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "scenario.schema";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let schema = environment.scenario().scenario_schema().await?;
            match &self.output {
                Some(destination) => {
                    let destination = standardized_path(destination, &environment.current_directory());
                    environment.write_file(&schema, &destination, self.force)?;
                    environment.write_standard_error(&format!("Wrote {}\n", destination.display()));
                }
                None => {
                    environment.write_standard_output(&format!("{}\n", String::from_utf8_lossy(&schema)));
                }
            }
            Ok(())
        }
        .await;
        output.finish(COMMAND, false, outcome)
    }
}
