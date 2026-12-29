//! An ordered list of tool calls run on one device, and what running it gave.

use std::sync::Arc;
use std::time::SystemTime;

use async_trait::async_trait;
use trail_application::{ApplicationLaunchOptions, ApplicationOperationReceipt};
use trail_base::TrailResult;
use trail_runtime::{
    ActionReceipt, InputAction, InputActionRequest, InputCompletionPolicy, PerceptionSnapshot, ScreenReaderExpectation,
    ScrollRequest, ScrollResult, SynchronizationResult, SynchronizationWaitRequest,
};

/// An ordered list of tool calls run on one device, each through the same runtime operation as its
/// own call: what an agent's batch and a Scenario's steps both become before they run.
#[derive(Debug, Clone, PartialEq)]
pub struct ActionPlan {
    pub steps: Vec<ActionPlanStep>,
}

impl ActionPlan {
    pub fn new(steps: Vec<ActionPlanStep>) -> Self {
        Self { steps }
    }
}

/// What a step does, already checked: the request its own call would make.
#[derive(Debug, Clone, PartialEq)]
pub enum ActionPlanStepCall {
    /// `completion` `None` = the plan's default (settled on the screen).
    Input {
        action: InputAction,
        completion: Option<InputCompletionPolicy>,
        scroll_into_view: bool,
        expect_screen_reader: Option<ScreenReaderExpectation>,
    },
    Wait(SynchronizationWaitRequest),
    /// An element wait whose unmet condition is a failed check (`assertion_failed`), not a
    /// timeout.
    AssertElement(SynchronizationWaitRequest),
    Scroll(ScrollRequest),
    Application(ActionPlanApplicationOperation),
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActionPlanStep {
    pub index: usize,
    /// The tool name as written (`fill`).
    pub tool: String,
    pub title: Option<String>,
    /// The step in a few words, secrets never in it: `fill @e3`.
    pub summary: String,
    /// The step's implicit wait and default settle; `None` =
    /// `ActionPlanExecutor::DEFAULT_TIMEOUT_MILLISECONDS`.
    pub timeout_milliseconds: Option<u64>,
    pub call: ActionPlanStepCall,
}

impl ActionPlanStep {
    /// A step with no title and the default timeout; set either on the value.
    pub fn new(index: usize, tool: impl Into<String>, summary: impl Into<String>, call: ActionPlanStepCall) -> Self {
        Self { index, tool: tool.into(), title: None, summary: summary.into(), timeout_milliseconds: None, call }
    }
}

/// The application operations a plan can run, as their own calls run them.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ActionPlanApplicationOperation {
    Launch(Option<String>, ApplicationLaunchOptions),
    Activate(Option<String>),
    Terminate(Option<String>),
    Uninstall(String),
    Reset(Option<String>),
    ClearData(Option<String>),
    OpenUrl(String),
}

/// How each operation of a plan reaches the device: the same calls the single tools make. The
/// daemon implements it over its own request path; tests over fakes.
#[async_trait]
pub trait ActionStepPerformer: Send + Sync {
    /// Whether the device gives samples of its picture to wait on. Without them a wait that names
    /// no app reads the tree of the screen in front.
    async fn offers_visual_sample(&self) -> TrailResult<bool>;
    async fn perform_input(&self, request: InputActionRequest) -> TrailResult<ActionReceipt>;
    async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult>;
    async fn scroll(&self, request: ScrollRequest) -> TrailResult<ScrollResult>;
    async fn perform_application_operation(
        &self,
        operation: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt>;
}

// MARK: Result

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ActionPlanResultVerdict {
    Running,
    Passed,
    Failed,
    Cancelled,
}

impl ActionPlanResultVerdict {
    pub const ALL: [Self; 4] = [Self::Running, Self::Passed, Self::Failed, Self::Cancelled];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Passed => "passed",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|verdict| verdict.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActionPlanResult {
    pub verdict: ActionPlanResultVerdict,
    pub started_at: SystemTime,
    pub finished_at: Option<SystemTime>,
    /// The step that ended the plan early.
    pub stopped_at: Option<usize>,
    pub steps: Vec<ActionPlanStepResult>,
    /// The screen after the last step that ran.
    pub synchronization: Option<SynchronizationResult>,
}

impl ActionPlanResult {
    pub fn is_finished(&self) -> bool {
        self.verdict != ActionPlanResultVerdict::Running
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ActionPlanStepResultVerdict {
    Pending,
    Running,
    Passed,
    Failed,
    Skipped,
}

impl ActionPlanStepResultVerdict {
    pub const ALL: [Self; 5] = [Self::Pending, Self::Running, Self::Passed, Self::Failed, Self::Skipped];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Running => "running",
            Self::Passed => "passed",
            Self::Failed => "failed",
            Self::Skipped => "skipped",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|verdict| verdict.as_str() == raw)
    }
}

/// Codes of a step's own verdict; a runtime failure carries the runtime's code.
pub struct ActionPlanStepResultCode;

impl ActionPlanStepResultCode {
    /// A wait did not hold in time.
    pub const SYNC_TIMEOUT: &'static str = "sync_timeout";
    /// An assertion did not hold in time: the app did not show what was expected.
    pub const ASSERTION_FAILED: &'static str = "assertion_failed";
    pub const CANCELLED: &'static str = "cancelled";
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActionPlanStepResult {
    pub index: usize,
    pub tool: String,
    pub title: Option<String>,
    pub summary: String,
    pub verdict: ActionPlanStepResultVerdict,
    pub code: Option<String>,
    pub message: Option<String>,
    pub duration_milliseconds: Option<u64>,
    /// The input may have reached the device before the step failed; it was not sent again.
    pub effect_uncertain: bool,
    /// Something worth knowing about a passed step (a settle that timed out).
    pub note: Option<String>,
    /// The step's full answer, as its own call gives it.
    pub detail: Option<ActionPlanStepDetail>,
    /// The screen the step read to do its work: the one it waited on before acting; else, for a step
    /// that waits for nothing first (a point, a scroll into view), the one it settled on after
    /// acting. `None` when it read none. Not masked: the screen is the platform's.
    pub screen: Option<Arc<PerceptionSnapshot>>,
}

/// What one step's own call answered.
#[derive(Debug, Clone, PartialEq)]
pub enum ActionPlanStepDetail {
    Input(ActionReceipt),
    Synchronization(SynchronizationResult),
    Scroll(ScrollResult),
    Application { receipt: ApplicationOperationReceipt, settled: Option<SynchronizationResult> },
}
