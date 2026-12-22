use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ElementQuery, ElementWaitCondition, ElementWaitUntil, PerceptionFormat, SynchronizationBrief,
    SynchronizationMode, SynchronizationTerminal, SynchronizationWaitResult,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct WaitCommand;

impl WaitCommand {
    pub fn command() -> Command {
        Command::new("wait")
            .about("Wait for a screen change, for stability, or for one element, without dispatching input.")
            .discussion("Exit status: 0 when the condition held, 2 when the wait timed out or its condition failed (the result is still printed), 1 when the command itself failed.")
            .subcommand(WaitScreenChangeCommand::command())
            .subcommand(WaitSettledCommand::command())
            .subcommand(WaitElementCommand::command())
    }
}

arguments! {
    pub struct WaitOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("App to watch. Defaults to the selected app in focus or the focused app."),
        timeout_ms: i64 = Arg::option().help("Total synchronization deadline in milliseconds.").default_value("10000"),
        poll_ms: i64 = Arg::option().help("Perception polling interval in milliseconds.").default_value("100"),
        quiet_ms: i64 = Arg::option().help("Required quiet window for settled completion, in milliseconds.").default_value("300"),
        signal: String = Arg::option().help("What the wait watches: semantic (the accessibility tree), visual (the screen image), or semanticAndVisual.").default_value("semantic"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct WaitScreenChangeCommand {
        options: WaitOptions,
    }
}

impl WaitScreenChangeCommand {
    pub fn command() -> Command {
        Command::new("screen-change").parses::<Self>()
    }
}

arguments! {
    pub struct WaitSettledCommand {
        options: WaitOptions,
    }
}

impl WaitSettledCommand {
    pub fn command() -> Command {
        Command::new("settled")
            .about("Wait until the screen stays still for the quiet window; an already still screen settles.")
            .parses::<Self>()
    }
}

arguments! {
    /// `trail wait element <until> [value]`: waits for one element, read where the tap resolves it,
    /// with `trail tap`/`trail fill`'s own query (D7).
    pub struct WaitElementCommand {
        until: String = Arg::argument().help("appears, disappears, actionable, or has-text."),
        value: Option<String> = Arg::argument().help("Exact accessibility ID or visible text (same as `trail tap`)."),
        selector: ElementSelectorOptions,
        text: Option<String> = Arg::option().help("Text the element must show; only with has-text."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("App to watch. Defaults to the selected app in focus or the focused app."),
        timeout_ms: i64 = Arg::option().help("Total wait deadline in milliseconds.").default_value("10000"),
        poll_ms: i64 = Arg::option().help("Polling interval in milliseconds.").default_value("100"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl WaitElementCommand {
    pub fn command() -> Command {
        Command::new("element")
            .about("Wait until an element appears, disappears, becomes actionable, or has a text.")
            .discussion("appears: one target on screen. disappears: none on screen. actionable: on screen, enabled, not moving, nothing on top. has-text: on screen with a value, label or title equal to --text. A timeout reports the last state seen (not found, offscreen, disabled, moving, covered, text mismatch); an ambiguous query fails at once, as a tap would.")
            .parses::<Self>()
    }
}

/// The exit code of a wait whose result is already printed: 0 when the condition held, 2 when it
/// did not (timed out or failed), so a script tells a wait that ran out from one that held without
/// parsing the output. 1 stays for a command that failed.
fn wait_exit(terminal: SynchronizationTerminal) -> Result<(), CommandFailure> {
    match terminal {
        SynchronizationTerminal::Changed | SynchronizationTerminal::Settled | SynchronizationTerminal::Satisfied => {
            Ok(())
        }
        SynchronizationTerminal::TimedOut | SynchronizationTerminal::Failed => Err(CommandFailure::Exit(2)),
    }
}

fn wait_result(
    output: &TrailCommandOutput<'_>,
    command: &str,
    result: &SynchronizationWaitResult,
    label: &str,
    json: bool,
) -> Operation<SynchronizationTerminal> {
    let brief = SynchronizationBrief::of_wait(result, PerceptionFormat::Compact);
    let human = synchronization_brief_description(&result.synchronization, label);
    output.success(command, &brief, json, &human)?;
    Ok(result.synchronization.terminal)
}

/// Prints the failure, or turns the printed result's terminal into the exit code.
fn end_wait(
    output: &TrailCommandOutput<'_>,
    command: &str,
    json: bool,
    outcome: Operation<SynchronizationTerminal>,
) -> Result<(), CommandFailure> {
    match outcome {
        Ok(terminal) => wait_exit(terminal),
        Err(error) => output.finish(command, json, Err(error)),
    }
}

async fn run_synchronization_wait(
    command: &str,
    mode: SynchronizationMode,
    options: &WaitOptions,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation<SynchronizationTerminal> = async {
        let timing =
            timing_values(options.timeout_ms, options.poll_ms, options.quiet_ms).ok_or_else(|| {
                TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "Synchronization timing values must be zero or greater.",
                )
            })?;
        let signal = synchronization_signal(&options.signal)?;
        let policy = completion_policy(mode, signal, options.app.clone(), timing)?;
        let selected = select_device(options.device.as_deref(), environment)?;
        let result = with_progress(
            environment,
            options.json,
            "Waiting for change…",
            environment.wait_for_synchronization(&selected, options.app.as_deref(), policy, None),
        )
        .await?;
        wait_result(&output, command, &result, "wait", options.json)
    }
    .await;
    end_wait(&output, command, options.json, outcome)
}

#[async_trait]
impl TrailRun for WaitScreenChangeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_synchronization_wait("wait.screen-change", SynchronizationMode::Change, &self.options, environment).await
    }
}

#[async_trait]
impl TrailRun for WaitSettledCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_synchronization_wait("wait.settled", SynchronizationMode::Settled, &self.options, environment).await
    }
}

/// `appears|disappears|actionable|has-text` and a query as `trail wait element` and
/// `trail assert element` take them.
pub(crate) fn element_condition(
    until: &str,
    query: ElementQuery,
    text: Option<String>,
) -> TrailClientResult<ElementWaitCondition> {
    let normalized = if until == "has-text" { ElementWaitUntil::HasText.as_str() } else { until };
    let Some(parsed) = ElementWaitUntil::from_raw(normalized) else {
        return Err(invalid_field(
            format!("Unknown wait condition '{until}'. Use appears, disappears, actionable, or has-text."),
            "until",
        ));
    };
    ElementWaitCondition::new(query, parsed, text)
}

#[async_trait]
impl TrailRun for WaitElementCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation<SynchronizationTerminal> = async {
            let query = self.selector.query(self.value.as_deref())?;
            let condition = element_condition(&self.until, query, self.text.clone())?;
            let (Ok(timeout), Ok(poll)) = (u64::try_from(self.timeout_ms), u64::try_from(self.poll_ms)) else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "Wait timing values must be zero or greater.",
                )
                .into());
            };
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = with_progress(
                environment,
                self.json,
                "Waiting for the element…",
                environment.wait_for_element(&selected, self.app.as_deref(), condition, timeout, poll),
            )
            .await?;
            wait_result(&output, "wait.element", &result, "element wait", self.json)
        }
        .await;
        end_wait(&output, "wait.element", self.json, outcome)
    }
}
