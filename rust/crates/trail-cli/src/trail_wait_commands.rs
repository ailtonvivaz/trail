use trail_args::{Arg, arguments};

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
        Command::new("screen-change")
            .parses::<Self>()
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

