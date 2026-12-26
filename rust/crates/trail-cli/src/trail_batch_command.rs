use std::collections::BTreeMap;

use async_trait::async_trait;
use serde_json::Value;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{
    TrailActionBatchStep, TrailActionBatchVariables, TrailCallConfirmation, TrailClientError, TrailClientErrorCode,
    TrailClientResult, TrailScenarioEnvironment,
};
use trail_client_models::{
    ActionBatchBrief, ElementAssertionBrief, PerceptionCompactRenderer, PerceptionFormat, TrailActionBatchResult,
    TrailActionBatchVerdict,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct BatchCommand;

impl BatchCommand {
    pub fn command() -> Command {
        Command::new("batch")
            .about("Run several known steps in one call, and read a batch by id.")
            .subcommand(BatchCommandRun::command())
            .subcommand(BatchCommandShow::command())
    }
}

arguments! {
    pub struct BatchCommandRun {
        confirmation: TrailConfirmationOptions,
        file: String = Arg::argument().help("JSON file of steps, or - for standard input."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        env: Vec<String> = Arg::option().help("A variable value, NAME=value. Repeatable; wins over --env-file and TRAIL_VAR_NAME."),
        env_file: Option<String> = Arg::option().help("A file of NAME=value lines."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BatchCommandRun {
    pub fn command() -> Command {
        Command::new("run")
            .about("Run up to 20 steps from a JSON file (or - for standard input). Press Ctrl-C to cancel.")
            .discussion("The file is a list of steps, or an object with \"steps\". A step is one tool with its MCP arguments, plus optional id, title and timeout:\n\n  [{\"fill\": {\"query\": \"@e3\", \"text\": \"Ada\"}}, {\"tap\": {\"query\": \"Save\"}, \"timeout\": \"5s\"}]\n\nEach step runs through its own call and the batch stops at the first failure. ${NAME} in a step comes from --env, --env-file or TRAIL_VAR_NAME in the environment; its value never comes back. On a physical device, erasing app data needs --confirm.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BatchCommandShow {
        batch_id: String = Arg::argument().help("Batch id, from `trail batch run`."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BatchCommandShow {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a batch from the last hour by id, with the full answer of each step that ran.")
            .parses::<Self>()
    }
}

pub struct AssertCommand;

impl AssertCommand {
    pub fn command() -> Command {
        Command::new("assert")
            .about("Check a condition on screen: passed or not.")
            .subcommand(AssertElementCommand::command())
    }
}

arguments! {
    pub struct AssertElementCommand {
        until: String = Arg::argument().help("appears, disappears, actionable, or has-text."),
        value: Option<String> = Arg::argument().help("Exact accessibility ID or visible text (same as `trail tap`)."),
        selector: ElementSelectorOptions,
        text: Option<String> = Arg::option().help("Text the element must show; only with has-text."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("App to read. Defaults to the selected app in focus or the focused app."),
        timeout_ms: i64 = Arg::option().help("How long the condition may take, in milliseconds.").default_value("5000"),
        poll_ms: i64 = Arg::option().help("Polling interval in milliseconds.").default_value("100"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AssertElementCommand {
    pub fn command() -> Command {
        Command::new("element")
            .about("Check that an element appears, disappears, is actionable, or has a text. Exits 2 when it does not.")
            .discussion("Waits up to --timeout-ms for the condition, then answers passed or not. A screen that cannot be read is an error (exit 1), never a failed assertion.")
            .parses::<Self>()
    }
}

/// Exit codes of `batch run` and `assert`: 0 passed, 1 the command failed, 2 a step failed, the
/// batch was cancelled or the condition did not hold.
const NOT_PASSED_EXIT_CODE: i32 = 2;

/// A JSON list of steps, or an object with `steps`.
pub(crate) fn batch_steps(data: &[u8]) -> TrailClientResult<Vec<TrailActionBatchStep>> {
    let invalid = |message: String| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    let mut list: Value =
        serde_json::from_slice(data).map_err(|_| invalid("The batch file is not valid JSON.".to_owned()))?;
    if let Value::Object(object) = &mut list
        && object.len() == 1
        && let Some(steps) = object.remove("steps")
    {
        list = steps;
    }
    let Value::Array(items) = list else {
        return Err(invalid(r#"A batch file is a list of steps, or an object with "steps"."#.to_owned()));
    };
    items
        .into_iter()
        .enumerate()
        .map(|(offset, item)| {
            let number = offset + 1;
            let Value::Object(step) = item else {
                let mut error =
                    invalid(format!(r#"Step {number} is not an object such as {{"tap": {{"query": "Save"}}}}."#));
                error.details = vec![TrailErrorDetail::new("step", number.to_string())];
                return Err(error);
            };
            Ok(step.into_iter().collect())
        })
        .collect()
}

/// `batch passed (id)`, a line per step that ran, then the screen after the last.
pub(crate) fn batch_brief_description(result: &TrailActionBatchResult) -> String {
    let brief = ActionBatchBrief::new(result, PerceptionFormat::Compact);
    let mut lines = vec![format!("batch {} ({})", raw(&brief.verdict), brief.batch_id)];
    for (offset, step) in brief.steps.iter().enumerate() {
        let title = step.title.as_deref().unwrap_or(&step.summary);
        let mut line = format!("{}. [{}] {title}", offset + 1, raw(&step.verdict));
        if let Some(code) = &step.code {
            let message = step.message.as_ref().map(|message| format!(": {message}")).unwrap_or_default();
            line += &format!(" — {code}{message}");
        }
        if step.effect_uncertain == Some(true) {
            line += " — may have reached the device; read the screen before retrying";
        }
        if let Some(note) = &step.note {
            line += &format!(" — {note}");
        }
        lines.push(line);
    }
    if let Some(skipped) = brief.skipped {
        let plural = if skipped == 1 { "" } else { "s" };
        lines.push(format!("{skipped} step{plural} not run"));
    }
    if let Some(screen) =
        result.synchronization.as_ref().and_then(|synchronization| synchronization.terminal_snapshot.as_deref())
    {
        lines.push(PerceptionCompactRenderer::text(screen));
    }
    lines.join("\n")
}

impl BatchCommandRun {
    async fn run_steps(&self, environment: &dyn CommandEnvironment) -> Operation<TrailActionBatchResult> {
        let source = if self.file == "-" {
            environment.read_standard_input()?
        } else {
            read_text_file(&self.file, environment)?.into_bytes()
        };
        let steps = batch_steps(&source)?;
        let mut explicit = BTreeMap::new();
        if let Some(env_file) = &self.env_file {
            explicit = TrailScenarioEnvironment::parse_env_file(&read_text_file(env_file, environment)?)?;
        }
        for assignment in &self.env {
            let (name, value) = TrailScenarioEnvironment::parse_assignment(assignment)?;
            explicit.insert(name, value);
        }
        let secrets = TrailActionBatchVariables::resolve(&steps, &explicit, &|name| environment.variable(name))?;
        let selected = select_device(self.device.as_deref(), environment)?;
        let batch_id = uuid::Uuid::new_v4().to_string();
        let run = TrailCallConfirmation::confirmed(
            self.confirmation.confirm,
            environment.batch().run_batch(&selected, &steps, &secrets, &batch_id),
        );
        let finished = tokio::select! {
            biased;
            result = run => Some(result?),
            () = environment.wait_for_interrupt() => None,
        };
        match finished {
            Some(result) => Ok(result),
            // Ctrl-C: stop the batch before its next step and report where it stopped.
            None => Ok(environment.batch().cancel_batch(&batch_id).await?),
        }
    }
}

#[async_trait]
impl TrailRun for BatchCommandRun {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let mut passed = true;
        let outcome: Operation = async {
            let result = self.run_steps(environment).await?;
            passed = result.verdict == TrailActionBatchVerdict::Passed;
            let brief = ActionBatchBrief::new(&result, PerceptionFormat::Compact);
            output.success("batch.run", &brief, self.json, &batch_brief_description(&result))
        }
        .await;
        output.finish("batch.run", self.json, outcome)?;
        if passed { Ok(()) } else { Err(CommandFailure::Exit(NOT_PASSED_EXIT_CODE)) }
    }
}

#[async_trait]
impl TrailRun for BatchCommandShow {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let detail = environment.batch().read_batch(&self.batch_id).await?;
            output.success("batch.show", &detail, self.json, &batch_brief_description(&detail.result))
        }
        .await;
        output.finish("batch.show", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AssertElementCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let mut passed = true;
        let outcome: Operation = async {
            let query = self.selector.query(self.value.as_deref())?;
            let condition = element_condition(&self.until, query, self.text.clone())?;
            let (Ok(timeout), Ok(poll)) = (u64::try_from(self.timeout_ms), u64::try_from(self.poll_ms)) else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "Timing values must be zero or greater.",
                )
                .into());
            };
            let selected = select_device(self.device.as_deref(), environment)?;
            let assertion =
                environment.batch().assert_element(&selected, self.app.as_deref(), condition, timeout, poll).await?;
            passed = assertion.passed;
            let label = if assertion.passed { "assertion passed ·" } else { "assertion failed ·" };
            let brief = ElementAssertionBrief::new(&assertion, PerceptionFormat::Compact);
            let human = synchronization_brief_description(&assertion.synchronization, label);
            output.success("assert.element", &brief, self.json, &human)
        }
        .await;
        output.finish("assert.element", self.json, outcome)?;
        if passed { Ok(()) } else { Err(CommandFailure::Exit(NOT_PASSED_EXIT_CODE)) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn steps_that_are_not_a_list_of_objects_are_refused_before_any_call() {
        let error = batch_steps(br#"[{"go_home": {}}, "tap"]"#).unwrap_err();
        let mut expected = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            r#"Step 2 is not an object such as {"tap": {"query": "Save"}}."#,
        );
        expected.details = vec![TrailErrorDetail::new("step", "2")];
        assert_eq!(error, expected);
    }
}
