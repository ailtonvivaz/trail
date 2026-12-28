//! `type` into a named field on the accessibility path. Keys have no destination: they reach
//! whatever holds focus when each one arrives. So no key is sent until the object holding focus is
//! the same object the target resolved to.
//!
//! - A field that already holds focus is not tapped (a tap there opens the edit menu, which eats the
//!   first key) and its caret stays where it is: the text goes in at the current selection.
//! - A field without focus is tapped; once focus has arrived, the caret moves to the end of its
//!   text, so the text is appended. A field the hit-test already saw without focus (neither
//!   editing nor focused, see [`IosSimulatorFieldAtPoint::unfocused`]) is tapped without reading
//!   focus first; any other field reads it first, so a focused one is never tapped.
//!
//! With `replacing` (a `fill`, or a clear with no text) the field's whole text is selected and
//! deleted by keys before the text is typed, so the app sees every edit as a person's keys: an input
//! mask, a React Native `onChange` and a SwiftUI binding all follow it.
//!
//! Focus that moves while the keys are being sent (a field that advances after N characters) is not
//! detected here; the Runtime's read of the field after the action shows what it holds.

use std::collections::HashSet;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{SharedClock, TrailResult, monotonic_deadline};
use trail_ios_shared::{IosAccessibilityTextFocus, IosFieldEditor, IosFocusMiss};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{InputKey, InputKeyModifier, PerformedTouch, PhysicalInputAction};

use crate::accessibility_surface::{IosSimulatorFieldAtPoint, IosSimulatorFieldIdentity};
use crate::input_plan::IosSimulatorInputPlan;

/// The device as directed typing drives it.
#[async_trait]
pub trait IosDirectedTypingDevice: Send {
    async fn focused(&mut self) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>>;
    /// Taps the field to give it focus, returning the touches drawn.
    async fn focus(&mut self) -> TrailResult<Vec<PerformedTouch>>;
    async fn send(&mut self, action: PhysicalInputAction) -> TrailResult<()>;
}

/// How long focus may take to arrive, and how often it is read.
#[derive(Clone)]
pub struct IosDirectedTypingTiming {
    pub clock: SharedClock,
    pub deadline: Duration,
    pub poll: Duration,
}

impl IosDirectedTypingTiming {
    pub fn new(clock: SharedClock) -> Self {
        Self { clock, deadline: IosAccessibilityTextFocus::DEADLINE, poll: IosAccessibilityTextFocus::POLL }
    }
}

pub struct IosDirectedTyping;

impl IosDirectedTyping {
    /// Command + Down Arrow: the end of the text, in single-line and multiline fields alike.
    pub fn caret_to_end() -> PhysicalInputAction {
        PhysicalInputAction::PressKey {
            key: InputKey::ArrowDown,
            modifiers: HashSet::from([InputKeyModifier::Command]),
        }
    }

    /// Shift + Command + Up Arrow: select from the caret to the start of the text. After
    /// `caret_to_end` it selects the whole text, in single-line and multiline fields alike.
    pub fn select_to_start() -> PhysicalInputAction {
        PhysicalInputAction::PressKey {
            key: InputKey::ArrowUp,
            modifiers: HashSet::from([InputKeyModifier::Shift, InputKeyModifier::Command]),
        }
    }

    pub fn delete_selection() -> PhysicalInputAction {
        PhysicalInputAction::PressKey { key: InputKey::DeleteBackward, modifiers: HashSet::new() }
    }

    /// Returns the touches it drew. Fails with `IosFieldEditor::unidentified` before any key is sent
    /// when focus never reaches the field; an error once the first key may have gone out is an
    /// unknown outcome.
    pub async fn perform(
        text: &str,
        replacing: bool,
        field: IosSimulatorFieldAtPoint,
        device: &mut dyn IosDirectedTypingDevice,
        timing: &IosDirectedTypingTiming,
    ) -> TrailResult<Vec<PerformedTouch>> {
        let identity = field.identity;
        let mut touches = Vec::new();
        if field.unfocused || miss(device.focused().await?, identity).is_some() {
            touches = device.focus().await?;
            let deadline = monotonic_deadline(timing.deadline, timing.clock.now());
            let mut last_miss = None;
            loop {
                match device.focused().await {
                    Ok(focused) => {
                        last_miss = miss(focused, identity);
                        if last_miss.is_none() {
                            break;
                        }
                    }
                    // The tree goes stale while the keyboard comes up. No key has gone out yet, so a
                    // failed read only means focus is not proven.
                    Err(error) => LOG
                        .debug("Focus read after the tap failed; reading again", &[("error", LogValue::error(&error))]),
                }
                if timing.clock.now() >= deadline {
                    return Err(IosFieldEditor::unidentified_because(last_miss));
                }
                timing.clock.sleep_for(timing.poll).await;
            }
            if !replacing {
                device.send(Self::caret_to_end()).await?;
            }
        }
        let typed = async {
            if replacing {
                device.send(Self::caret_to_end()).await?;
                device.send(Self::select_to_start()).await?;
                device.send(Self::delete_selection()).await?;
            }
            if !text.is_empty() {
                device.send(PhysicalInputAction::TypeFocused { text: text.to_owned() }).await?;
            }
            Ok(())
        };
        typed.await.map_err(IosSimulatorInputPlan::unknown_outcome)?;
        Ok(touches)
    }
}

/// Why focus is not on the resolved object yet, or `None` when it is.
fn miss(
    focused: Result<IosSimulatorFieldIdentity, IosFocusMiss>,
    identity: IosSimulatorFieldIdentity,
) -> Option<IosFocusMiss> {
    match focused {
        Ok(current) => (current != identity).then_some(IosFocusMiss::ObjectChanged),
        Err(miss) => Some(miss),
    }
}
