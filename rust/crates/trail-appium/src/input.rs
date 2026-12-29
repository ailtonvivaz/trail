//! Touch and text. An element is touched where the Runtime found it in the tree; a touch or a key
//! is sent once and never again. Only a fill, which replaces the whole text, may write again.

use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{
    ElementGrounding, GroundedElement, InputConnection, InputKey, InputKeyModifier, InputResolution,
    InputResolutionMethod, NormalizedPoint, PerformedTouch, PerformedTouchLog, PhysicalInputAction,
    PlatformActionResult, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
    SessionComponentFailure, TapHitTest,
};

use crate::LOG;
use crate::commands::Call;
use crate::connection::AppiumConnection;
use crate::failure::{Effect, unavailable};
use crate::geometry::Surface;

const TAP_HOLD_MILLISECONDS: u64 = 50;
const DOUBLE_TAP_GAP_MILLISECONDS: u64 = 100;
/// The field takes the keyboard a moment after the tap.
const FOCUS_ATTEMPTS: u32 = 10;
const FOCUS_POLL: Duration = Duration::from_millis(200);
/// How many times a fill writes a text the field shows with letters missing.
const FILL_ATTEMPTS: u32 = 3;
const ELEMENT_KEY: &str = "element-6066-11e4-a52e-4f735466cecf";

/// One finger's path, in the driver's coordinates.
struct Finger {
    steps: Vec<Value>,
}

impl Finger {
    fn at(surface: &Surface, point: NormalizedPoint) -> Self {
        let mut finger = Self { steps: Vec::new() };
        finger.move_to(surface, point, 0);
        finger
    }

    fn move_to(&mut self, surface: &Surface, point: NormalizedPoint, milliseconds: u64) {
        let (x, y) = surface.driver_point(point);
        self.steps.push(json!({
            "type": "pointerMove", "origin": "viewport", "x": x, "y": y, "duration": milliseconds
        }));
    }

    fn down(&mut self) {
        self.steps.push(json!({ "type": "pointerDown", "button": 0 }));
    }

    fn up(&mut self) {
        self.steps.push(json!({ "type": "pointerUp", "button": 0 }));
    }

    fn pause(&mut self, milliseconds: u64) {
        self.steps.push(json!({ "type": "pause", "duration": milliseconds }));
    }

    fn call(self) -> Call {
        Call::post(
            "actions",
            json!({ "actions": [{
                "type": "pointer",
                "id": "finger1",
                "parameters": { "pointerType": "touch" },
                "actions": self.steps,
            }] }),
        )
    }
}

fn touches(surface: &Surface, action: &PhysicalInputAction) -> Option<Finger> {
    use PhysicalInputAction as Action;
    Some(match action {
        Action::Tap { point } => {
            let mut finger = Finger::at(surface, *point);
            finger.down();
            finger.pause(TAP_HOLD_MILLISECONDS);
            finger.up();
            finger
        }
        Action::DoubleTap { point } => {
            let mut finger = Finger::at(surface, *point);
            for tap in 0..2 {
                if tap > 0 {
                    finger.pause(DOUBLE_TAP_GAP_MILLISECONDS);
                }
                finger.down();
                finger.pause(TAP_HOLD_MILLISECONDS);
                finger.up();
            }
            finger
        }
        Action::LongPress { point, duration } => {
            let mut finger = Finger::at(surface, *point);
            finger.down();
            finger.pause(duration.milliseconds);
            finger.up();
            finger
        }
        Action::Swipe { from, to, duration } => {
            let mut finger = Finger::at(surface, *from);
            finger.down();
            finger.move_to(surface, *to, duration.milliseconds);
            finger.up();
            finger
        }
        Action::Drag { from, to, hold_duration, move_duration } => {
            let mut finger = Finger::at(surface, *from);
            finger.down();
            finger.pause(hold_duration.milliseconds);
            finger.move_to(surface, *to, move_duration.milliseconds);
            finger.up();
            finger
        }
        _ => return None,
    })
}

fn key_actions(keys: impl IntoIterator<Item = (bool, String)>) -> Call {
    let actions: Vec<Value> = keys
        .into_iter()
        .map(|(down, value)| json!({ "type": if down { "keyDown" } else { "keyUp" }, "value": value }))
        .collect();
    Call::post("actions", json!({ "actions": [{ "type": "key", "id": "keyboard", "actions": actions }] }))
}

/// The WebDriver code and the Android key code of a key.
fn key_codes(key: InputKey) -> (&'static str, u32) {
    match key {
        InputKey::Return => ("\u{E007}", 66),
        InputKey::DeleteBackward => ("\u{E003}", 67),
        InputKey::Tab => ("\u{E004}", 61),
        InputKey::Escape => ("\u{E00C}", 111),
        InputKey::Space => (" ", 62),
        InputKey::ArrowUp => ("\u{E013}", 19),
        InputKey::ArrowDown => ("\u{E015}", 20),
        InputKey::ArrowLeft => ("\u{E012}", 21),
        InputKey::ArrowRight => ("\u{E014}", 22),
    }
}

fn modifier_codes(modifier: InputKeyModifier) -> (&'static str, u32) {
    match modifier {
        InputKeyModifier::Shift => ("\u{E008}", 1),
        InputKeyModifier::Control => ("\u{E009}", 4096),
        InputKeyModifier::Option => ("\u{E00A}", 2),
        InputKeyModifier::Command => ("\u{E03D}", 65536),
    }
}

/// Whether `shown` is `written` with some of its letters missing. A field that shows nothing took the
/// text and moved on, like a search or a code that submits itself: writing again would submit twice.
fn lost_letters(written: &str, shown: &str) -> bool {
    let mut left = written.chars();
    !shown.is_empty() && shown.len() < written.len() && shown.chars().all(|letter| left.any(|other| other == letter))
}

fn unsupported(what: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InputUnsupported, format!("{what} is not available on an Appium device."))
        .detail("capability", what)
        .generation_intact()
}

/// Where the element is touched, or why it cannot be.
fn element_point(surface: &Surface, element: &GroundedElement, action_id: &str) -> TrailResult<NormalizedPoint> {
    let refused = |cause: &str, message: &str| {
        Err(TapHitTest::not_hittable_error(cause, message, &element.element_id, Some(action_id), Vec::new())
            .generation_intact())
    };
    if !element.enabled {
        return refused("disabled", "The element is disabled, so there is nothing to activate.");
    }
    let frame = &element.signature.frame_in_screen_points;
    if frame.is_empty() {
        return refused("zero_size", "The element has no size, so there is nowhere to tap.");
    }
    let (x, y) = element
        .activation_point_in_screen_points
        .as_ref()
        .map_or_else(|| (frame.x + frame.width / 2.0, frame.y + frame.height / 2.0), |point| (point.x, point.y));
    let viewport = &surface.geometry.viewport_in_screen_points;
    match NormalizedPoint::new(x / viewport.width, y / viewport.height) {
        Ok(point) => Ok(point),
        Err(_) => refused("offscreen", "The element is off screen; scroll it into view and ask again."),
    }
}

impl AppiumConnection {
    async fn touch(&self, surface: &Surface, action: &PhysicalInputAction) -> TrailResult<()> {
        let finger = touches(surface, action)
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "A key action reached the touch path."))?;
        self.session.run("touch", Effect::Change, vec![finger.call()]).await.map(drop)
    }

    /// Types where the focus is, one press and release per character.
    async fn type_text(&self, text: &str) -> TrailResult<()> {
        let keys = text.chars().flat_map(|character| {
            let character = if character == '\n' { "\u{E007}".to_owned() } else { character.to_string() };
            [(true, character.clone()), (false, character)]
        });
        self.session.run("typing", Effect::Change, vec![key_actions(keys)]).await.map(drop)
    }

    async fn press(&self, key: InputKey, modifiers: impl Iterator<Item = InputKeyModifier>) -> TrailResult<()> {
        let mut modifiers: Vec<_> = modifiers.map(modifier_codes).collect();
        modifiers.sort_unstable_by_key(|(_, state)| *state);
        let (code, android_code) = key_codes(key);
        if self.is_ios() {
            let mut keys: Vec<(bool, String)> = modifiers.iter().map(|(code, _)| (true, (*code).to_owned())).collect();
            keys.extend([(true, code.to_owned()), (false, code.to_owned())]);
            keys.extend(modifiers.iter().rev().map(|(code, _)| (false, (*code).to_owned())));
            return self.session.run("key press", Effect::Change, vec![key_actions(keys)]).await.map(drop);
        }
        let state: u32 = modifiers.iter().map(|(_, state)| state).sum();
        self.press_android(android_code, state).await
    }

    async fn press_android(&self, key_code: u32, meta_state: u32) -> TrailResult<()> {
        let mut arguments = json!({ "keycode": key_code });
        if meta_state != 0 {
            arguments["metastate"] = meta_state.into();
        }
        let forms =
            vec![Call::mobile("pressKey", arguments.clone()), Call::post("appium/device/press_keycode", arguments)];
        self.session.run("key press", Effect::Change, forms).await.map(drop)
    }

    async fn physical(&self, action: &PhysicalInputAction) -> TrailResult<Vec<PerformedTouch>> {
        use PhysicalInputAction as Action;
        match action {
            Action::Tap { .. }
            | Action::DoubleTap { .. }
            | Action::LongPress { .. }
            | Action::Swipe { .. }
            | Action::Drag { .. } => {
                let surface = self.surface().await?;
                self.touch(&surface, action).await?;
                Ok(PerformedTouch::from_action(action, 0).into_iter().collect())
            }
            Action::TypeFocused { text } => self.type_text(text).await.map(|()| Vec::new()),
            Action::PressKey { key, modifiers } => {
                self.press(*key, modifiers.iter().copied()).await.map(|()| Vec::new())
            }
            Action::Home if self.is_ios() => {
                let forms = vec![Call::mobile("pressButton", json!({ "name": "home" }))];
                self.session.run("home", Effect::Change, forms).await.map(|_| Vec::new())
            }
            Action::Home => self.press_android(3, 0).await.map(|()| Vec::new()),
            Action::Back { .. } if self.is_ios() => Err(unavailable("system back")),
            Action::Back { .. } => {
                let forms = vec![Call::post("back", json!({}))];
                self.session.run("back", Effect::Change, forms).await.map(|_| Vec::new())
            }
            Action::AppSwitcher => Err(unsupported("The app switcher")),
            Action::Shake => Err(unsupported("Shaking")),
            Action::PressButton { .. } => Err(unsupported("Pressing a hardware button")),
            Action::MultiTouch(_) => Err(unsupported("A gesture of several fingers")),
        }
    }

    /// The field with the keyboard, once it is the one touched at `point`.
    async fn focused_field(&self, surface: &Surface, point: NormalizedPoint) -> TrailResult<String> {
        let (x, y) = surface.driver_point(point);
        for attempt in 0..FOCUS_ATTEMPTS {
            if attempt > 0 {
                self.session.sleep(FOCUS_POLL).await;
            }
            let active = match self.session.send(&reqwest::Method::GET, "element/active", None, Effect::Read).await {
                Ok(active) => active,
                Err(failure) if failure.is_no_such("element") => {
                    LOG.debug("No element has the keyboard yet", &[]);
                    continue;
                }
                Err(failure) => return Err(self.session.error(&failure, "focused field", Effect::Read)),
            };
            let id = active.get(ELEMENT_KEY).or_else(|| active.get("ELEMENT")).and_then(Value::as_str);
            let Some(id) = id.filter(|id| !id.contains(['/', '?', '#'])) else { continue };
            let rect = self.session.read(&format!("element/{id}/rect"), "focused field").await?;
            let side = |name: &str| rect.get(name).and_then(Value::as_f64);
            let holds = side("x").zip(side("y")).zip(side("width").zip(side("height"))).is_some_and(
                |((left, top), (width, height))| x >= left && x <= left + width && y >= top && y <= top + height,
            );
            if holds {
                return Ok(id.to_owned());
            }
        }
        Err(TrailError::new(
            TrailErrorCode::TargetNotActionable,
            "The field did not take the keyboard, so nothing was written. Check the screen and ask again.",
        )
        .generation_intact())
    }

    /// Replaces the text of `field`. The driver types faster than some apps take the letters (a field
    /// whose text the app sets back at every edit), so what the field shows is read, and a text with
    /// letters missing is written again. The same text twice is the app's own rule, like a length limit.
    async fn fill(&self, field: &str, text: &str) -> TrailResult<()> {
        let mut before = None;
        for _ in 0..FILL_ATTEMPTS {
            let clear = vec![Call::post(format!("element/{field}/clear"), json!({}))];
            self.session.run("clearing a field", Effect::Change, clear).await?;
            if text.is_empty() {
                return Ok(());
            }
            let write = vec![Call::post(format!("element/{field}/value"), json!({ "text": text }))];
            self.session.run("filling a field", Effect::Change, write).await?;
            // A line break may submit, so a text with one is written once, whatever the field shows.
            if text.contains(['\n', '\r']) {
                return Ok(());
            }
            let path = format!("element/{field}/text");
            let shown = match self.session.send(&reqwest::Method::GET, &path, None, Effect::Read).await {
                Ok(shown) => shown.as_str().unwrap_or_default().to_owned(),
                // The app may leave the screen as soon as the text is complete.
                Err(failure) => {
                    let error = self.session.error(&failure, "filled field", Effect::Read);
                    LOG.debug("The filled field could not be read back", &[("error.type", LogValue::error(&error))]);
                    return Ok(());
                }
            };
            if !lost_letters(text, &shown) || before.as_ref() == Some(&shown) {
                return Ok(());
            }
            LOG.debug("The filled field shows letters missing", &[]);
            before = Some(shown);
        }
        Err(TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The field lost letters each time the text was written. Read the screen before filling it again.",
        )
        .generation_intact())
    }

    async fn element(
        &self,
        action: &PlatformElementInputAction,
        grounding: &GroundedElement,
        action_id: &str,
    ) -> TrailResult<PlatformActionResult> {
        let started = self.session.now();
        let surface = self.surface().await?;
        let point = element_point(&surface, grounding, action_id)?;
        let mut resolution = InputResolution::new(InputResolutionMethod::LiveResolvedPoint);
        resolution.target = Some(action.target().clone());
        resolution.point = Some(point);
        resolution.frame_in_screen_points = Some(grounding.signature.frame_in_screen_points);
        resolution.geometry = Some(surface.geometry);
        let resolution_nanoseconds = self.session.now().saturating_sub(started);
        let dispatched = self.session.now();
        let mut log = PerformedTouchLog::new(dispatched);
        let touch = match action {
            PlatformElementInputAction::DoubleTap { .. } => PhysicalInputAction::DoubleTap { point },
            PlatformElementInputAction::LongPress { duration, .. } => {
                PhysicalInputAction::LongPress { point, duration: *duration }
            }
            _ => PhysicalInputAction::Tap { point },
        };
        self.touch(&surface, &touch).await?;
        log.add(PerformedTouch::from_action(&touch, 0).into_iter().collect(), dispatched);
        match action {
            PlatformElementInputAction::Type { text, .. } => {
                self.focused_field(&surface, point).await?;
                self.type_text(text).await?;
            }
            PlatformElementInputAction::Fill { text, .. } => {
                let field = self.focused_field(&surface, point).await?;
                self.fill(&field, text).await?;
            }
            _ => {}
        }
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds,
            dispatch_nanoseconds: self.session.now().saturating_sub(dispatched),
            touches: log.touches,
        })
    }
}

#[async_trait]
impl InputConnection for AppiumConnection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.require_open()?;
        let _command = self.session.command()?;
        let result = match &request.action {
            PlatformInputAction::Physical(action) => {
                let dispatched = self.session.now();
                let performed = self.physical(action).await?;
                let mut log = PerformedTouchLog::new(dispatched);
                log.add(performed, dispatched);
                PlatformActionResult {
                    resolution: None,
                    resolution_nanoseconds: 0,
                    dispatch_nanoseconds: self.session.now().saturating_sub(dispatched),
                    touches: log.touches,
                }
            }
            PlatformInputAction::Element(action) => {
                let Some(grounding) = request.grounding.as_deref() else {
                    return Err(TrailError::new(
                        TrailErrorCode::Internal,
                        "Element input arrived without the element the Runtime grounded.",
                    )
                    .detail("actionId", request.action_id.as_str()));
                };
                self.element(action, grounding, &request.action_id).await?
            }
        };
        // What the action opened is part of its answer.
        self.refresh_front().await;
        Ok(result)
    }
}
