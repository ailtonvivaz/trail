use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    /// `trail scroll [value]`: scrolls until an element qualifies, or one page without a target.
    /// Same daemon operation as MCP `scroll` and `trail tap --scroll-into-view` (protocol
    /// 1.61, J3): the daemon picks the container and the direction and stops at the end of the list.
    pub struct ScrollCommand {
        value: Option<String> = Arg::argument().help("Exact accessibility ID or visible text of the element to bring in."),
        selector: ElementSelectorOptions,
        until: Option<String> = Arg::option().help("appears, actionable (default with a query) or has-text."),
        text: Option<String> = Arg::option().help("Text the element must show; only with has-text."),
        direction: String = Arg::option().help("auto (default), up, down, left or right: where the content advances.").default_value("auto"),
        within_identifier: Option<String> = Arg::option().long("within-id").help("Container to scroll: exact accessibility identifier."),
        within_label: Option<String> = Arg::option().help("Container to scroll: exact accessibility label."),
        within_value: Option<String> = Arg::option().help("Container to scroll: exact visible text."),
        within_role: Option<String> = Arg::option().help("Container to scroll: canonical perception role."),
        max_swipes: i64 = Arg::option().help("Most swipes to spend (1...50).").default_value("10"),
        timeout_ms: i64 = Arg::option().help("Total deadline in milliseconds.").default_value("30000"),
        app: Option<String> = Arg::option().help("Scroll the selected app in focus or the focused app."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        expect_screen_reader: Option<String> = Arg::option().help("on|off: fail with screen_reader_state_mismatch, nothing run, unless the reader is in that state."),
    }
}

impl ScrollCommand {
    pub fn command() -> Command {
        Command::new("scroll")
            .about("Scroll until an element qualifies, or one page.")
            .discussion("With an element query (the VALUE argument, --id, --label, --role, --index; the same query as `trail tap`), scrolls until the element is --until appears, actionable (default) or has-text (with --text), and stops at the end of the list. Without a query it scrolls one page. --direction auto follows the target, or goes down and turns back once at the end; down shows what is below. --within-* names the container to scroll (default: the target's scrollable ancestor, else the largest on screen). Failures report the swipes spent and the last direction.")
            .parses::<Self>()
    }
}

