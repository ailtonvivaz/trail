use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    pub struct InputLeafOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        app: Option<String> = Arg::option().help("Require this app for one action. Element actions otherwise expect the selected app in focus."),
        completion: String = Arg::option().help("Completion policy: dispatch, change, or settled.").default_value("dispatch"),
        timeout_ms: i64 = Arg::option().help("Total synchronization deadline in milliseconds.").default_value("10000"),
        poll_ms: i64 = Arg::option().help("Perception polling interval in milliseconds.").default_value("100"),
        quiet_ms: i64 = Arg::option().help("Required quiet window for settled completion, in milliseconds.").default_value("300"),
        signal: String = Arg::option().help("What change and settled watch: semantic (the accessibility tree), visual (the screen image), or semanticAndVisual.").default_value("semantic"),
        scroll_into_view: bool = Arg::flag().help("Element actions only: scroll until the element is actionable first (as `trail scroll`), then act."),
        expect_screen_reader: Option<String> = Arg::option().help("on|off: fail with screen_reader_state_mismatch, nothing run, unless the reader is in that state."),
    }
}

arguments! {
    pub struct ElementSelectorOptions {
        accessibility_identifier: Option<String> = Arg::option().long("id").help("Exact accessibility identifier."),
        label: Option<String> = Arg::option().help("Exact accessibility label (combines with --id, --role and text)."),
        role: Option<String> = Arg::option().help("Canonical perception role."),
        index: Option<i64> = Arg::option().help("Zero-based index when an exact query matches more than once."),
    }
}

arguments! {
    pub struct InputTapCommand {
        value: Option<String> = Arg::argument().help("Exact accessibility ID, visible text, or @eN, the reference a snapshot printed (e23)."),
        leaf: InputLeafOptions,
        at: Option<String> = Arg::option().help("Normalized point as X,Y."),
        fingers: i64 = Arg::option().help("Fingers on the screen together, 1...5.").default_value("1"),
        selector: ElementSelectorOptions,
    }
}

impl InputTapCommand {
    pub fn command() -> Command {
        Command::new("tap")
            .discussion("--fingers 2...5 taps with that many fingers at once, laid out like a hand around --at or the center of the element.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputDoubleTapCommand {
        value: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        at: Option<String> = Arg::option().help("Normalized point as X,Y."),
        selector: ElementSelectorOptions,
    }
}

impl InputDoubleTapCommand {
    pub fn command() -> Command {
        Command::new("double-tap")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputLongPressCommand {
        value: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        at: Option<String> = Arg::option().help("Normalized point as X,Y."),
        duration_ms: i64 = Arg::option().help("Press duration in milliseconds.").default_value("650"),
        selector: ElementSelectorOptions,
    }
}

impl InputLongPressCommand {
    pub fn command() -> Command {
        Command::new("long-press")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputSwipeCommand {
        leaf: InputLeafOptions,
        from: String = Arg::option().help("Normalized start point as X,Y."),
        to: String = Arg::option().help("Normalized end point as X,Y."),
        duration_ms: i64 = Arg::option().help("Movement duration in milliseconds.").default_value("300"),
        fingers: i64 = Arg::option().help("Fingers moving together, 1...5.").default_value("1"),
    }
}

impl InputSwipeCommand {
    pub fn command() -> Command {
        Command::new("swipe")
            .discussion("--fingers 2...5 swipes with that many fingers together, laid out like a hand (a three-finger swipe).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputPinchCommand {
        value: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        at: Option<String> = Arg::option().help("Normalized center as X,Y (0.5,0.5 is the screen center)."),
        scale: f64 = Arg::option().help("Radius multiplier 0.1...10: above 1 spreads (zoom in), below 1 pinches (zoom out).").default_value("1.0"),
        degrees: f64 = Arg::option().help("Rotation in degrees, -720...720; positive is clockwise on screen.").default_value("0.0"),
        fingers: i64 = Arg::option().help("Fingers of the hand that spreads, closes or turns, 2...5.").default_value("2"),
        duration_ms: i64 = Arg::option().help("Movement duration in milliseconds.").default_value("300"),
        selector: ElementSelectorOptions,
    }
}

impl InputPinchCommand {
    pub fn command() -> Command {
        Command::new("pinch")
            .about("Two or more fingers around a point or element: pinch, spread or rotate.")
            .discussion("--scale above 1 spreads the fingers apart (zoom in), below 1 brings them together (zoom out); --degrees turns them (positive is clockwise on screen, -720...720). Both can combine; at least one must change (scale 1 with --degrees is a rotation). The target is --at X,Y or an element (its center); --at 0.5,0.5 is the screen center. Fingers that would leave the screen fail with invalid_argument: move the target or use a scale nearer 1.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputDragCommand {
        leaf: InputLeafOptions,
        from: String = Arg::option().help("Normalized start point as X,Y."),
        to: String = Arg::option().help("Normalized end point as X,Y."),
        hold_ms: i64 = Arg::option().help("Initial hold duration in milliseconds.").default_value("500"),
        duration_ms: i64 = Arg::option().help("Movement duration in milliseconds.").default_value("500"),
    }
}

impl InputDragCommand {
    pub fn command() -> Command {
        Command::new("drag")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputTypeCommand {
        value: Option<String> = Arg::argument().help("Text to type. With --stdin, leave it out: the argument is then the element."),
        element: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        stdin: bool = Arg::flag().help("Read the complete UTF-8 value from standard input."),
        focused: bool = Arg::flag().help("Type into the currently focused element."),
        selector: ElementSelectorOptions,
    }
}

impl InputTypeCommand {
    pub fn command() -> Command {
        Command::new("type")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputFillCommand {
        value: Option<String> = Arg::argument().help("Text to fill; an empty value clears. With --stdin, leave it out: the argument is then the element."),
        element: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        stdin: bool = Arg::flag().help("Read the complete UTF-8 value from standard input."),
        selector: ElementSelectorOptions,
    }
}

impl InputFillCommand {
    pub fn command() -> Command {
        Command::new("fill")
            .about("Replace a field's whole value.")
            .discussion("Unlike `type`, which appends at the caret, `fill` clears the field first. It checks nothing: an input mask may format the text and a field may filter it. With --completion change or settled, the result shows the field as that read saw it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputClearCommand {
        element: Option<String> = Arg::argument().help(help::EXACT_ACCESSIBILITY_ID_VISIBLE),
        leaf: InputLeafOptions,
        selector: ElementSelectorOptions,
    }
}

impl InputClearCommand {
    pub fn command() -> Command {
        Command::new("clear-text")
            .about("Empty a field (a fill with no text).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputKeyCommand {
        key: String = Arg::argument().help("Key name: return, deleteBackward, tab, escape, space, arrowUp, arrowDown, arrowLeft, arrowRight."),
        modifier: Vec<String> = Arg::option().help("Modifier held around the key; repeat for several: shift, control, option, command."),
        leaf: InputLeafOptions,
    }
}

impl InputKeyCommand {
    pub fn command() -> Command {
        Command::new("press-key")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputHomeCommand {
        leaf: InputLeafOptions,
    }
}

impl InputHomeCommand {
    pub fn command() -> Command {
        Command::new("home")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputBackCommand {
        leaf: InputLeafOptions,
        best_effort: bool = Arg::flag().help("On iOS, try an edge swipe and require a visible change."),
    }
}

impl InputBackCommand {
    pub fn command() -> Command {
        Command::new("back")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputAppSwitcherCommand {
        leaf: InputLeafOptions,
    }
}

impl InputAppSwitcherCommand {
    pub fn command() -> Command {
        Command::new("app-switcher")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputShakeCommand {
        leaf: InputLeafOptions,
    }
}

impl InputShakeCommand {
    pub fn command() -> Command {
        Command::new("shake")
            .parses::<Self>()
    }
}

arguments! {
    pub struct InputButtonCommand {
        button: String = Arg::argument().help("Button: volumeUp, volumeDown, power, action, cameraControl. Only the ones the device has."),
        hold: u64 = Arg::option().help("How long the button stays down, in milliseconds (0...10000). The device decides what a long hold means.").default_value("100"),
        leaf: InputLeafOptions,
    }
}

impl InputButtonCommand {
    pub fn command() -> Command {
        Command::new("press-button")
            .about("Press a hardware button on the device body (down, hold, up).")
            .parses::<Self>()
    }
}

