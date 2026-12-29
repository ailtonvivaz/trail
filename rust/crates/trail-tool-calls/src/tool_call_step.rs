//! A decoded step: the tool call as the wire request of that tool's own call would carry it, so the
//! daemon maps and runs it through the same code as the single call.

use std::collections::BTreeSet;
use std::error::Error;
use std::fmt;

use trail_api as api;

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallStep {
    pub index: usize,
    /// The tool name as written (`fill`).
    pub tool: String,
    pub title: Option<String>,
    /// The step's implicit wait and settle, from the `timeout` key.
    pub timeout_milliseconds: Option<i64>,
    /// A wait or assertion inherits the Scenario limit only from the step's own timeout.
    pub inherits_scenario_timeout: bool,
    /// The step in a few words, before any `${NAME}` is replaced: `fill @e3`, `tap "Save"`.
    pub summary: String,
    pub call: ToolCall,
    /// The `${NAME}` placeholders the step uses.
    pub variables: BTreeSet<String>,
}

/// What a step does, in wire terms.
#[derive(Debug, Clone, PartialEq)]
pub enum ToolCall {
    Input(ToolCallInput),
    Wait(ToolCallWait),
    AssertElement(ToolCallAssertion),
    Scroll(ToolCallScroll),
    Notification(trail_application::NotificationOperation),
    Application(ToolCallApplication),
}

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallInput {
    pub action: api::InputAction,
    /// `None` when the step did not say: the executor applies its default.
    pub completion: Option<api::InputCompletionPolicy>,
    pub scroll_into_view: bool,
    pub expect_screen_reader: Option<api::ScreenReaderExpectation>,
    /// Whether the action names an element (it waits for it to be actionable first).
    pub targets_element: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallWait {
    pub application_id: Option<String>,
    pub policy: api::InputCompletionPolicy,
    pub element: Option<api::ElementWaitCondition>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallAssertion {
    pub application_id: Option<String>,
    pub element: api::ElementWaitCondition,
    pub timeout_milliseconds: Option<i64>,
    pub poll_interval_milliseconds: Option<i64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallScroll {
    pub application_id: Option<String>,
    pub until: Option<api::ElementWaitCondition>,
    pub direction: Option<api::ScrollDirection>,
    pub within: Option<api::ElementQuery>,
    pub max_swipes: Option<i64>,
    pub timeout_milliseconds: Option<i64>,
    pub expect_screen_reader: Option<api::ScreenReaderExpectation>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCallApplication {
    pub operation: api::ApplicationOperation,
    pub application_id: Option<String>,
    pub url: Option<String>,
    pub relaunch: Option<bool>,
    pub arguments: Option<Vec<String>>,
}

/// A step that cannot run, said before anything runs: which step, which tool and which argument.
///
/// Written as `Step 3 (fill): ...`, steps counted from 1 as a person reads them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolCallError {
    pub step: usize,
    pub tool: Option<String>,
    pub field: Option<String>,
    pub message: String,
}

impl fmt::Display for ToolCallError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "Step {}", self.step + 1)?;
        if let Some(tool) = &self.tool {
            write!(formatter, " ({tool})")?;
        }
        write!(formatter, ": {}", self.message)
    }
}

impl Error for ToolCallError {}
