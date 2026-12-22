use std::collections::BTreeSet;

use async_trait::async_trait;
use trail_api as api;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_client::Refusal;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ActionBrief, ActionReceipt, ApplicationTarget, CompletionOptions, ElementInputAction, ElementMultiTouch,
    ElementQuery, ElementQuerySource, HardwareButton, InputAction, InputCompletionPolicy, InputDuration, InputKey,
    InputKeyModifier, InputLimits, MultiTouchGesture, NormalizedPoint, PerceptionFormat, PerceptionRole,
    PhysicalInputAction, ScreenReaderExpectation, SynchronizationMode, SynchronizationSignal,
};

use crate::environment::CommandEnvironment;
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
        Command::new("double-tap").parses::<Self>()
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
        Command::new("long-press").parses::<Self>()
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
            .discussion(
                "--fingers 2...5 swipes with that many fingers together, laid out like a hand (a three-finger swipe).",
            )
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
        Command::new("drag").parses::<Self>()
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
        Command::new("type").parses::<Self>()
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
        Command::new("clear-text").about("Empty a field (a fill with no text).").parses::<Self>()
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
        Command::new("press-key").parses::<Self>()
    }
}

arguments! {
    pub struct InputHomeCommand {
        leaf: InputLeafOptions,
    }
}

impl InputHomeCommand {
    pub fn command() -> Command {
        Command::new("home").parses::<Self>()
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
        Command::new("back").parses::<Self>()
    }
}

arguments! {
    pub struct InputAppSwitcherCommand {
        leaf: InputLeafOptions,
    }
}

impl InputAppSwitcherCommand {
    pub fn command() -> Command {
        Command::new("app-switcher").parses::<Self>()
    }
}

arguments! {
    pub struct InputShakeCommand {
        leaf: InputLeafOptions,
    }
}

impl InputShakeCommand {
    pub fn command() -> Command {
        Command::new("shake").parses::<Self>()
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

/// A refusal of one argument, naming it in the `field` detail.
pub(crate) fn invalid_field(message: impl Into<String>, field: &str) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    error.details = vec![TrailErrorDetail::new("field", field)];
    error
}

impl InputLeafOptions {
    fn screen_reader_expectation(&self) -> TrailClientResult<Option<api::ScreenReaderExpectation>> {
        screen_reader_expectation(self.expect_screen_reader.as_deref())
    }

    fn completion_policy(&self, action: &InputAction) -> TrailClientResult<InputCompletionPolicy> {
        let Some(mode) = SynchronizationMode::from_raw(&self.completion) else {
            return Err(invalid_field(format!("Unknown completion policy '{}'.", self.completion), "completion"));
        };
        if mode == SynchronizationMode::Dispatch {
            if matches!(action, InputAction::Physical(_)) && self.app.is_some() {
                return Err(invalid_field("--app with physical input requires --completion change or settled.", "app"));
            }
            return Ok(InputCompletionPolicy::dispatch());
        }
        let timing = timing_values(self.timeout_ms, self.poll_ms, self.quiet_ms)
            .ok_or_else(|| invalid_field("Synchronization timing values must be zero or greater.", "timeoutMs"))?;
        completion_policy(mode, synchronization_signal(&self.signal)?, self.app.clone(), timing)
    }
}

pub(crate) fn screen_reader_expectation(raw: Option<&str>) -> TrailClientResult<Option<api::ScreenReaderExpectation>> {
    match raw {
        None => Ok(None),
        Some("on") => Ok(Some(api::ScreenReaderExpectation::On)),
        Some("off") => Ok(Some(api::ScreenReaderExpectation::Off)),
        Some(other) => Err(invalid_field(
            format!("Unknown screen reader expectation '{other}'. Use on or off."),
            "expectScreenReader",
        )),
    }
}

/// Timeout, poll interval and quiet window, when none is negative.
pub(crate) fn timing_values(timeout: i64, poll: i64, quiet: i64) -> Option<(u64, u64, u64)> {
    Some((u64::try_from(timeout).ok()?, u64::try_from(poll).ok()?, u64::try_from(quiet).ok()?))
}

pub(crate) fn completion_policy(
    mode: SynchronizationMode,
    signal: SynchronizationSignal,
    application_id: Option<String>,
    (timeout, poll, quiet): (u64, u64, u64),
) -> TrailClientResult<InputCompletionPolicy> {
    let mut options = CompletionOptions::new(mode);
    options.signal = signal;
    options.application_id = application_id;
    options.timeout_milliseconds = timeout;
    options.poll_interval_milliseconds = poll;
    options.quiet_window_milliseconds = quiet;
    InputCompletionPolicy::new(options)
}

/// `--signal`, shared by input completion and the explicit waits.
pub(crate) fn synchronization_signal(value: &str) -> TrailClientResult<SynchronizationSignal> {
    SynchronizationSignal::from_raw(value).ok_or_else(|| {
        invalid_field(format!("Unknown signal '{value}'. Use semantic, visual, or semanticAndVisual."), "signal")
    })
}

impl ElementSelectorOptions {
    pub(crate) fn is_empty(&self) -> bool {
        self.accessibility_identifier.is_none() && self.label.is_none() && self.role.is_none() && self.index.is_none()
    }

    pub(crate) fn query(&self, value: Option<&str>) -> TrailClientResult<ElementQuery> {
        let role = match &self.role {
            Some(role) => Some(
                PerceptionRole::from_raw(role)
                    .ok_or_else(|| invalid_field(format!("Unknown perception role '{role}'."), "role"))?,
            ),
            None => None,
        };
        // `@e23` is the reference the snapshot printed for an element (`e23 button "Pay"`): it
        // names that element whatever its text or identifier. Plain `e23` stays text or an id.
        let reference = value.filter(|value| {
            value.strip_prefix("@e").is_some_and(|digits| !digits.is_empty() && digits.chars().all(char::is_numeric))
        });
        ElementQuery::new(ElementQuerySource {
            value: if reference.is_some() { None } else { value.map(str::to_owned) },
            label: self.label.clone(),
            accessibility_identifier: self.accessibility_identifier.clone(),
            role,
            index: self.index,
            element_id: reference.map(str::to_owned),
        })
    }
}

fn application_target(identifier: Option<&str>) -> TrailClientResult<ApplicationTarget> {
    match identifier {
        Some(identifier) => ApplicationTarget::identifier(identifier),
        None => Ok(ApplicationTarget::Foreground),
    }
}

fn parse_point(value: &str, field: &str) -> TrailClientResult<NormalizedPoint> {
    let parts: Vec<&str> = value.split(',').collect();
    let parsed = match parts.as_slice() {
        [x, y] => x.parse::<f64>().ok().zip(y.parse::<f64>().ok()),
        _ => None,
    };
    let Some((x, y)) = parsed else {
        return Err(invalid_field("Expected a normalized point in X,Y form.", field));
    };
    NormalizedPoint::new(x, y).map_err(Refusal::into_client)
}

fn parse_fingers(value: i64, minimum: i64) -> TrailClientResult<i64> {
    let maximum = MultiTouchGesture::MAXIMUM_FINGERS;
    if !(minimum..=maximum).contains(&value) {
        return Err(invalid_field(format!("--fingers must be within {minimum}...{maximum}."), "fingers"));
    }
    Ok(value)
}

fn parse_duration(value: i64, field: &str) -> TrailClientResult<InputDuration> {
    let milliseconds = u64::try_from(value).map_err(|_| invalid_field("Duration must be zero or greater.", field))?;
    InputDuration::new(milliseconds)
}

/// Where a gesture is aimed: `--at`, or the element the value and selectors name.
enum Aim {
    Point(NormalizedPoint),
    Element(ApplicationTarget, ElementQuery),
}

fn aim(
    point: Option<&str>,
    value: Option<&str>,
    app: Option<&str>,
    selector: &ElementSelectorOptions,
) -> TrailClientResult<Aim> {
    let application = application_target(app)?;
    if let Some(point) = point {
        if value.is_some() || !selector.is_empty() {
            return Err(invalid_field("--at cannot be combined with element selectors.", "at"));
        }
        return Ok(Aim::Point(parse_point(point, "at")?));
    }
    if value.is_none() && selector.is_empty() {
        return Err(invalid_field("The action requires --at or an element query.", "query"));
    }
    Ok(Aim::Element(application, selector.query(value)?))
}

fn multi_finger_target(
    point: Option<&str>,
    value: Option<&str>,
    app: Option<&str>,
    selector: &ElementSelectorOptions,
    physical: impl FnOnce(NormalizedPoint) -> MultiTouchGesture,
    element: ElementMultiTouch,
) -> TrailClientResult<InputAction> {
    Ok(match aim(point, value, app, selector)? {
        Aim::Point(point) => InputAction::Physical(PhysicalInputAction::MultiTouch(physical(point))),
        Aim::Element(application, query) => {
            InputAction::Element(ElementInputAction::MultiTouch { application, query, gesture: element })
        }
    })
}

/// The text and the element of `type` and `fill`. With `--stdin` the text is never an argument, so
/// a lone argument can only name the element; beside `--id` or `--label`, which already name it, the
/// argument is a text given twice.
fn input_text_and_element(
    command: &str,
    value: Option<&str>,
    element: Option<&str>,
    selector: &ElementSelectorOptions,
    use_standard_input: bool,
    environment: &dyn CommandEnvironment,
) -> Operation<(String, Option<String>)> {
    if !use_standard_input {
        let Some(value) = value else {
            return Err(invalid_field("Provide the text as an argument or with --stdin.", "text").into());
        };
        return Ok((value.to_owned(), element.map(str::to_owned)));
    }
    let named_by_option = selector.accessibility_identifier.is_some() || selector.label.is_some();
    if element.is_some() || (value.is_some() && named_by_option) {
        return Err(invalid_field(
            format!(
                "With --stdin the text comes from standard input, so pass only the element: trail {command} --stdin <element>."
            ),
            "text",
        )
        .into());
    }
    let data = environment.read_standard_input()?;
    let text = String::from_utf8(data).ok().filter(|text| text.len() <= InputLimits::MAXIMUM_TEXT_BYTES);
    let Some(text) = text else {
        return Err(invalid_field("Standard input must be valid UTF-8 within 16384 bytes.", "stdin").into());
    };
    Ok((text, value.map(str::to_owned)))
}

/// An input receipt as its `ActionBrief`.
fn input_result(output: &TrailCommandOutput<'_>, command: &str, receipt: &ActionReceipt, json: bool) -> Operation {
    let brief = ActionBrief::new(receipt, PerceptionFormat::Compact);
    output.success(command, &brief, json, &input_brief_description(receipt))
}

async fn perform_input(
    command: &str,
    leaf: &InputLeafOptions,
    action: InputAction,
    environment: &dyn CommandEnvironment,
    output: &TrailCommandOutput<'_>,
) -> Operation {
    let policy = leaf.completion_policy(&action)?;
    if leaf.scroll_into_view && !matches!(action, InputAction::Element(_)) {
        return Err(invalid_field(
            "--scroll-into-view only applies to an element action, not to a point or a key.",
            "scrollIntoView",
        )
        .into());
    }
    let selected = select_device(leaf.device.as_deref(), environment)?;
    let stage =
        if leaf.scroll_into_view { "Scrolling to the element and performing input…" } else { "Performing input…" };
    let receipt = with_progress(environment, leaf.json, stage, async {
        let expectation = leaf.screen_reader_expectation()?;
        environment.perform_input(&selected, action, policy, leaf.scroll_into_view, expectation).await
    })
    .await?;
    input_result(output, command, &receipt, leaf.json)
}

async fn run_input_command(
    command: &str,
    leaf: &InputLeafOptions,
    action: TrailClientResult<InputAction>,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async { perform_input(command, leaf, action?, environment, &output).await }.await;
    output.finish(command, leaf.json, outcome)
}

impl InputTapCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let count = parse_fingers(self.fingers, 1)?;
        let (point, value, app) = (self.at.as_deref(), self.value.as_deref(), self.leaf.app.as_deref());
        if count < 2 {
            return Ok(match aim(point, value, app, &self.selector)? {
                Aim::Point(point) => InputAction::Physical(PhysicalInputAction::Tap { point }),
                Aim::Element(application, query) => {
                    InputAction::Element(ElementInputAction::Tap { application, query })
                }
            });
        }
        multi_finger_target(
            point,
            value,
            app,
            &self.selector,
            |point| MultiTouchGesture::Tap { point, fingers: count },
            ElementMultiTouch::Tap { fingers: count },
        )
    }
}

#[async_trait]
impl TrailRun for InputTapCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("tap", &self.leaf, self.action(), environment).await
    }
}

impl InputDoubleTapCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let aim = aim(self.at.as_deref(), self.value.as_deref(), self.leaf.app.as_deref(), &self.selector)?;
        Ok(match aim {
            Aim::Point(point) => InputAction::Physical(PhysicalInputAction::DoubleTap { point }),
            Aim::Element(application, query) => {
                InputAction::Element(ElementInputAction::DoubleTap { application, query })
            }
        })
    }
}

#[async_trait]
impl TrailRun for InputDoubleTapCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("double-tap", &self.leaf, self.action(), environment).await
    }
}

impl InputLongPressCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let duration = parse_duration(self.duration_ms, "durationMs")?;
        let aim = aim(self.at.as_deref(), self.value.as_deref(), self.leaf.app.as_deref(), &self.selector)?;
        Ok(match aim {
            Aim::Point(point) => InputAction::Physical(PhysicalInputAction::LongPress { point, duration }),
            Aim::Element(application, query) => {
                InputAction::Element(ElementInputAction::LongPress { application, query, duration })
            }
        })
    }
}

#[async_trait]
impl TrailRun for InputLongPressCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("long-press", &self.leaf, self.action(), environment).await
    }
}

impl InputSwipeCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let fingers = parse_fingers(self.fingers, 1)?;
        let from = parse_point(&self.from, "from")?;
        let to = parse_point(&self.to, "to")?;
        let duration = parse_duration(self.duration_ms, "durationMs")?;
        Ok(InputAction::Physical(if fingers < 2 {
            PhysicalInputAction::Swipe { from, to, duration }
        } else {
            PhysicalInputAction::MultiTouch(MultiTouchGesture::Swipe { from, to, fingers, duration })
        }))
    }
}

#[async_trait]
impl TrailRun for InputSwipeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("swipe", &self.leaf, self.action(), environment).await
    }
}

impl InputPinchCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let fingers = parse_fingers(self.fingers, 2)?;
        let duration = parse_duration(self.duration_ms, "durationMs")?;
        let (scale, degrees) = (self.scale, self.degrees);
        multi_finger_target(
            self.at.as_deref(),
            self.value.as_deref(),
            self.leaf.app.as_deref(),
            &self.selector,
            |center| MultiTouchGesture::Pinch { center, scale, degrees, fingers, duration },
            ElementMultiTouch::Pinch { scale, degrees, fingers, duration },
        )
    }
}

#[async_trait]
impl TrailRun for InputPinchCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("pinch", &self.leaf, self.action(), environment).await
    }
}

impl InputDragCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        Ok(InputAction::Physical(PhysicalInputAction::Drag {
            from: parse_point(&self.from, "from")?,
            to: parse_point(&self.to, "to")?,
            hold_duration: parse_duration(self.hold_ms, "holdMs")?,
            move_duration: parse_duration(self.duration_ms, "durationMs")?,
        }))
    }
}

#[async_trait]
impl TrailRun for InputDragCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("drag", &self.leaf, self.action(), environment).await
    }
}

#[async_trait]
impl TrailRun for InputTypeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let (text, target) = input_text_and_element(
                "type",
                self.value.as_deref(),
                self.element.as_deref(),
                &self.selector,
                self.stdin,
                environment,
            )?;
            let action = if self.focused {
                if target.is_some() || !self.selector.is_empty() {
                    return Err(invalid_field("--focused cannot be combined with element selectors.", "focused").into());
                }
                InputAction::Physical(PhysicalInputAction::TypeFocused { text })
            } else {
                if target.is_none() && self.selector.is_empty() {
                    return Err(invalid_field(
                        "type needs an element to type into, or --focused for the element that has focus.",
                        "element",
                    )
                    .into());
                }
                InputAction::Element(ElementInputAction::Type {
                    application: application_target(self.leaf.app.as_deref())?,
                    query: self.selector.query(target.as_deref())?,
                    text,
                })
            };
            perform_input("type", &self.leaf, action, environment, &output).await
        }
        .await;
        output.finish("type", self.leaf.json, outcome)
    }
}

#[async_trait]
impl TrailRun for InputFillCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let (text, target) = input_text_and_element(
                "fill",
                self.value.as_deref(),
                self.element.as_deref(),
                &self.selector,
                self.stdin,
                environment,
            )?;
            let action = InputAction::Element(ElementInputAction::Fill {
                application: application_target(self.leaf.app.as_deref())?,
                query: self.selector.query(target.as_deref())?,
                text,
            });
            perform_input("fill", &self.leaf, action, environment, &output).await
        }
        .await;
        output.finish("fill", self.leaf.json, outcome)
    }
}

impl InputClearCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        Ok(InputAction::Element(ElementInputAction::Fill {
            application: application_target(self.leaf.app.as_deref())?,
            query: self.selector.query(self.element.as_deref())?,
            text: String::new(),
        }))
    }
}

#[async_trait]
impl TrailRun for InputClearCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("clear-text", &self.leaf, self.action(), environment).await
    }
}

fn listed(names: impl Iterator<Item = &'static str>) -> String {
    names.collect::<Vec<_>>().join(", ")
}

impl InputKeyCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let Some(key) = InputKey::from_raw(&self.key) else {
            let valid = listed(InputKey::ALL.iter().map(InputKey::as_str));
            return Err(invalid_field(format!("Unknown input key '{}'. Valid keys: {valid}.", self.key), "key"));
        };
        let mut modifiers = BTreeSet::new();
        for name in &self.modifier {
            let Some(parsed) = InputKeyModifier::from_raw(name) else {
                let valid = listed(InputKeyModifier::ALL.iter().map(InputKeyModifier::as_str));
                return Err(invalid_field(
                    format!("Unknown key modifier '{name}'. Valid modifiers: {valid}."),
                    "modifier",
                ));
            };
            modifiers.insert(parsed);
        }
        Ok(InputAction::Physical(PhysicalInputAction::PressKey { key, modifiers }))
    }
}

#[async_trait]
impl TrailRun for InputKeyCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("press-key", &self.leaf, self.action(), environment).await
    }
}

#[async_trait]
impl TrailRun for InputHomeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = Ok(InputAction::Physical(PhysicalInputAction::Home));
        run_input_command("home", &self.leaf, action, environment).await
    }
}

#[async_trait]
impl TrailRun for InputAppSwitcherCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = Ok(InputAction::Physical(PhysicalInputAction::AppSwitcher));
        run_input_command("app-switcher", &self.leaf, action, environment).await
    }
}

#[async_trait]
impl TrailRun for InputShakeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = Ok(InputAction::Physical(PhysicalInputAction::Shake));
        run_input_command("shake", &self.leaf, action, environment).await
    }
}

impl InputButtonCommand {
    fn action(&self) -> TrailClientResult<InputAction> {
        let Some(button) = HardwareButton::from_raw(&self.button) else {
            let valid = listed(HardwareButton::ALL.iter().map(HardwareButton::as_str));
            return Err(invalid_field(
                format!("Unknown hardware button '{}'. Valid buttons: {valid}.", self.button),
                "button",
            ));
        };
        let hold = InputDuration::new(self.hold)?;
        Ok(InputAction::Physical(PhysicalInputAction::PressButton { button, hold }))
    }
}

#[async_trait]
impl TrailRun for InputButtonCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_input_command("press-button", &self.leaf, self.action(), environment).await
    }
}

#[async_trait]
impl TrailRun for InputBackCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let leaf = &self.leaf;
        let outcome: Operation = async {
            let selected = select_device(leaf.device.as_deref(), environment)?;
            let action = InputAction::Physical(PhysicalInputAction::Back { best_effort: self.best_effort });
            let policy = if self.best_effort {
                let timing = timing_values(leaf.timeout_ms, leaf.poll_ms, leaf.quiet_ms).ok_or_else(|| {
                    invalid_field("Synchronization timing values must be zero or greater.", "timeoutMs")
                })?;
                completion_policy(SynchronizationMode::Change, SynchronizationSignal::Visual, None, timing)?
            } else {
                leaf.completion_policy(&action)?
            };
            let receipt = with_progress(environment, leaf.json, "Performing Back…", async {
                let expectation = leaf.screen_reader_expectation()?;
                environment.perform_input(&selected, action, policy, false, expectation).await
            })
            .await?;
            input_result(&output, "back", &receipt, leaf.json)
        }
        .await;
        output.finish("back", leaf.json, outcome)
    }
}
