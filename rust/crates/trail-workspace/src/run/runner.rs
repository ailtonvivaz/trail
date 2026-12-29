use std::fmt::Write as _;
use std::future::Future;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::SystemTime;

use sha2::{Digest, Sha256};
use time::OffsetDateTime;
use tokio_util::sync::CancellationToken;
use trail_base::{SharedClock, TrailError, TrailErrorCode};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{PerceptionRequest, PerceptionSnapshot};
use trail_session::{
    ActionPlan, ActionPlanExecutor, ActionPlanResultVerdict, ActionPlanStepDetail, ActionPlanStepResult,
    ActionPlanStepResultVerdict, DeviceSessionAccess, SecretMask,
};
use trail_tool_calls::{ToolCallObject, ToolCallValue};

use super::{
    ScenarioEvidenceMode, ScenarioRun, ScenarioRunDevice, ScenarioRunEvidence, ScenarioRunFailure, ScenarioRunPoint,
    ScenarioRunRect, ScenarioRunResolved, ScenarioRunSource, ScenarioRunStarter, ScenarioRunStep,
    ScenarioRunStepVerdict, ScenarioRunStore, ScenarioRunVerdict,
};
use crate::{Scenario, ScenarioEnvironment};

static LOG: Logger = Logger::new(Area::Workspace, "scenario-run");

#[derive(Debug, Clone)]
pub struct ScenarioRunRequest {
    pub run_id: String,
    pub scenario: Scenario,
    pub file_name: String,
    pub source: String,
    pub environment: ScenarioEnvironment,
    pub device: ScenarioRunDevice,
    pub started_by: Option<ScenarioRunStarter>,
    /// The Scenario's steps as the runtime runs them, with the Run's values in place.
    pub plan: ActionPlan,
    /// Whether every step records a fresh screenshot and snapshot, or only the one that failed.
    pub evidence: ScenarioEvidenceMode,
}

/// Runs a Scenario on one Session (the caller holds one owner from the first step to the last).
/// The steps run through `ActionPlanExecutor`, the same executor as an agent's batch: each step
/// waits for its target, acts like its own call, settles, and the first failure stops the Run.
/// What the Scenario adds is evidence and the Run written to the store and handed to `observe`
/// after every change, so `run.json` and the `scenarioRun` topic always say the same.
///
/// Evidence costs no extra reads by default: a step that passed keeps the snapshot of the screen it
/// already read (none when it read none), and only a step that failed gets a fresh screenshot and
/// snapshot. `ScenarioEvidenceMode::All` captures both fresh after every step.
#[derive(Clone)]
pub struct ScenarioRunner {
    pub store: ScenarioRunStore,
    now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    clock: SharedClock,
}

impl ScenarioRunner {
    /// `clock` times the steps; the Run's dates come from the system's wall clock (`with_now`
    /// replaces it).
    pub fn new(store: ScenarioRunStore, clock: SharedClock) -> Self {
        Self { store, now: Arc::new(SystemTime::now), clock }
    }

    #[must_use]
    pub fn with_now(mut self, now: impl Fn() -> SystemTime + Send + Sync + 'static) -> Self {
        self.now = Arc::new(now);
        self
    }

    fn date(&self) -> OffsetDateTime {
        OffsetDateTime::from((self.now)())
    }

    /// The Run as it starts: every step `pending`. The caller publishes it before `run`.
    pub fn initial_run(&self, request: &ScenarioRunRequest) -> ScenarioRun {
        let mask = &request.environment.mask;
        ScenarioRun {
            id: request.run_id.clone(),
            scenario: ScenarioRunSource {
                name: request.scenario.name.clone(),
                file_name: request.file_name.clone(),
                sha256: sha256(&request.source),
            },
            device: request.device.clone(),
            app: request.scenario.app.clone(),
            started_by: request.started_by.clone(),
            started_at: self.date(),
            finished_at: None,
            verdict: ScenarioRunVerdict::Running,
            error: None,
            evidence_mode: Some(request.evidence),
            steps: request
                .scenario
                .steps
                .iter()
                .enumerate()
                .map(|(index, step)| ScenarioRunStep {
                    index,
                    title: step.title.clone(),
                    tool: step.tool.clone(),
                    summary: mask.apply(&step.summary),
                    arguments: Some(masked_object(&step.arguments(), mask)),
                    source: Some(mask.apply(&step.source)),
                    line: step.position.map(|position| position.line),
                    column: step.position.map(|position| position.column),
                    verdict: ScenarioRunStepVerdict::Pending,
                    code: None,
                    message: None,
                    duration_milliseconds: None,
                    effect_uncertain: None,
                    resolved: None,
                    evidence: None,
                })
                .collect(),
        }
    }

    /// Runs every step and returns the finished Run. Cancellation (`cancelled`) fails the current
    /// step as `cancelled` and still writes the Run.
    pub async fn run<O, Fut>(
        &self,
        request: &ScenarioRunRequest,
        access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        observe: O,
    ) -> ScenarioRun
    where
        O: Fn(ScenarioRun) -> Fut + Send + Sync,
        Fut: Future<Output = ()> + Send,
    {
        let run = self.initial_run(request);
        let mask = &request.environment.mask;
        if let Err(error) = check_device(request, access) {
            let message = mask.apply(&error.message);
            return self.refuse(run, error.code, message, &observe, false).await;
        }
        if let Err(error) = self.store.prepare(&run.id) {
            LOG.error(
                "Run folder could not be created",
                &[("run", LogValue::id(&run.id)), ("error.type", LogValue::error_type(&error))],
            );
            let message = format!("Could not create the Run folder ({error}).");
            return self.refuse(run, TrailErrorCode::Internal, message, &observe, true).await;
        }
        self.publish(&run, &observe).await;

        let progress = Mutex::new(run);
        let current = || progress.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let executor =
            ActionPlanExecutor::new(Arc::new(access.clone()), self.clock.clone()).with_mask(mask.clone()).with_now({
                let now = self.now.clone();
                move || now()
            });
        let (progress_ref, current_ref, observe_ref) = (&progress, &current, &observe);
        let result = executor
            .run(&request.plan, cancelled, |result| async move {
                let mut run = current_ref();
                for (position, step) in result.steps.iter().enumerate().take(run.steps.len()) {
                    let finished = matches!(
                        step.verdict,
                        ActionPlanStepResultVerdict::Passed | ActionPlanStepResultVerdict::Failed
                    );
                    // Evidence is taken once, when the step first has its verdict.
                    let recorded = matches!(
                        run.steps[position].verdict,
                        ScenarioRunStepVerdict::Passed | ScenarioRunStepVerdict::Failed
                    );
                    if finished && !recorded && step.duration_milliseconds.is_some() {
                        let failed = step.verdict == ActionPlanStepResultVerdict::Failed;
                        let evidence = if failed || request.evidence == ScenarioEvidenceMode::All {
                            self.evidence(&run.id, position, &request.scenario.app, access, mask).await
                        } else {
                            self.reused_evidence(&run.id, position, step.screen.as_deref(), mask)
                        };
                        run.steps[position].evidence = evidence;
                    }
                    apply(step, &mut run.steps[position]);
                }
                run.verdict = verdict(result.verdict);
                if result.is_finished() {
                    run.finished_at = Some(result.finished_at.map_or_else(|| self.date(), OffsetDateTime::from));
                }
                *progress_ref.lock().unwrap_or_else(PoisonError::into_inner) = run.clone();
                self.publish(&run, observe_ref).await;
            })
            .await;
        let mut finished = current();
        finished.verdict = verdict(result.verdict);
        finished.finished_at = finished.finished_at.or_else(|| Some(self.date()));
        finished
    }

    /// The Run ends before its first step: every step skipped.
    async fn refuse<O, Fut>(
        &self,
        mut run: ScenarioRun,
        code: TrailErrorCode,
        message: String,
        observe: &O,
        write: bool,
    ) -> ScenarioRun
    where
        O: Fn(ScenarioRun) -> Fut,
        Fut: Future<Output = ()>,
    {
        run.error = Some(ScenarioRunFailure { code: code.as_str().to_owned(), message });
        run.verdict = ScenarioRunVerdict::Failed;
        run.finished_at = Some(self.date());
        for step in &mut run.steps {
            step.verdict = ScenarioRunStepVerdict::Skipped;
        }
        if write {
            self.publish(&run, observe).await;
        } else {
            observe(run.clone()).await;
        }
        run
    }

    /// The snapshot of the screen a passed step already read, with no screenshot and no new read.
    /// A step that read no screen has no evidence, which is not an error.
    fn reused_evidence(
        &self,
        run_id: &str,
        index: usize,
        screen: Option<&PerceptionSnapshot>,
        mask: &SecretMask,
    ) -> Option<ScenarioRunEvidence> {
        let snapshot = screen?;
        let write = || {
            let data = Self::encode_snapshot(snapshot, mask)?;
            self.store.write_evidence(&data, run_id, &format!("{index:03}-snapshot.json")).map_err(|e| e.to_string())
        };
        Some(match write() {
            Ok(path) => ScenarioRunEvidence { snapshot: Some(path), ..ScenarioRunEvidence::default() },
            Err(error) => {
                LOG.debug(
                    "Step snapshot not written",
                    &[
                        ("run", LogValue::id(run_id)),
                        ("step", LogValue::public(index)),
                        ("error", LogValue::private(&error)),
                    ],
                );
                ScenarioRunEvidence { error: Some(format!("snapshot: {error}")), ..ScenarioRunEvidence::default() }
            }
        })
    }

    /// The snapshot as the Run's folder keeps it, with every secret hidden. The secrets are hidden in
    /// the texts themselves, before they are written as JSON: escaped, a secret with a quote, a
    /// backslash or a line break would no longer match.
    fn encode_snapshot(snapshot: &PerceptionSnapshot, mask: &SecretMask) -> Result<Vec<u8>, String> {
        let mut value = serde_json::to_value(snapshot).map_err(|error| error.to_string())?;
        if !mask.is_empty() {
            mask_texts(&mut value, mask);
        }
        ScenarioRunStore::encode(&value).map_err(|error| error.to_string())
    }

    /// A fresh screenshot and snapshot of the screen after a step, as the device shows it. Missing
    /// evidence is noted, never a failure.
    async fn evidence(
        &self,
        run_id: &str,
        index: usize,
        app: &str,
        access: &DeviceSessionAccess,
        mask: &SecretMask,
    ) -> Option<ScenarioRunEvidence> {
        let mut evidence = ScenarioRunEvidence::default();
        let mut problems = Vec::new();
        let prefix = format!("{index:03}");
        let not_captured = |message: &'static str, error: &str| {
            LOG.debug(
                message,
                &[
                    ("run", LogValue::id(run_id)),
                    ("step", LogValue::public(index)),
                    ("error", LogValue::private(error)),
                ],
            );
        };
        let screenshot = async {
            let capture = access.capture_screenshot().await.map_err(|error| error.message)?;
            let name = format!("{prefix}-screenshot.png");
            self.store.write_evidence(&capture.png, run_id, &name).map_err(|error| error.to_string())
        };
        match screenshot.await {
            Ok(path) => evidence.screenshot = Some(path),
            Err(error) => {
                not_captured("Step screenshot not captured", &error);
                problems.push(format!("screenshot: {error}"));
            }
        }
        let snapshot = async {
            let requested = PerceptionRequest::new(app).map_err(|error| error.message)?;
            let snapshot = access.capture_perception_snapshot(Some(requested)).await.map_err(|error| error.message)?;
            let data = Self::encode_snapshot(&snapshot, mask)?;
            let name = format!("{prefix}-snapshot.json");
            self.store.write_evidence(&data, run_id, &name).map_err(|error| error.to_string())
        };
        match snapshot.await {
            Ok(path) => evidence.snapshot = Some(path),
            Err(error) => {
                not_captured("Step snapshot not captured", &error);
                problems.push(format!("snapshot: {error}"));
            }
        }
        evidence.error = (!problems.is_empty()).then(|| problems.join("; "));
        Some(evidence)
    }

    async fn publish<O, Fut>(&self, run: &ScenarioRun, observe: &O)
    where
        O: Fn(ScenarioRun) -> Fut,
        Fut: Future<Output = ()>,
    {
        if let Err(error) = self.store.write(run) {
            LOG.error(
                "run.json not written",
                &[("run", LogValue::id(&run.id)), ("error.type", LogValue::error_type(&error))],
            );
        }
        observe(run.clone()).await;
    }
}

fn check_device(request: &ScenarioRunRequest, access: &DeviceSessionAccess) -> Result<(), TrailError> {
    if request.device.id != access.device_id().as_str() {
        return Err(TrailError::new(TrailErrorCode::DeviceChanged, "The device changed before the Run started."));
    }
    match request.scenario.platform {
        Some(platform) if platform != request.device.platform => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            format!("The scenario is for {}; the device is {}.", platform.as_str(), request.device.platform.as_str()),
        )),
        _ => Ok(()),
    }
}

fn apply(step: &ActionPlanStepResult, run_step: &mut ScenarioRunStep) {
    use ActionPlanStepResultVerdict as Source;
    run_step.verdict = match step.verdict {
        Source::Pending => ScenarioRunStepVerdict::Pending,
        Source::Running => ScenarioRunStepVerdict::Running,
        Source::Passed => ScenarioRunStepVerdict::Passed,
        Source::Failed => ScenarioRunStepVerdict::Failed,
        Source::Skipped => ScenarioRunStepVerdict::Skipped,
    };
    run_step.code.clone_from(&step.code);
    run_step.message = if step.verdict == Source::Passed { step.note.clone() } else { step.message.clone() };
    run_step.duration_milliseconds = step.duration_milliseconds;
    run_step.effect_uncertain = step.effect_uncertain.then_some(true);
    if let Some(ActionPlanStepDetail::Input(receipt)) = &step.detail
        && let Some(resolution) = &receipt.resolution
    {
        run_step.resolved = Some(ScenarioRunResolved {
            point: resolution.point.map(|point| ScenarioRunPoint { x: point.x, y: point.y }),
            frame_in_screen_points: resolution.frame_in_screen_points.map(|frame| ScenarioRunRect {
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
            }),
        });
    }
}

fn verdict(source: ActionPlanResultVerdict) -> ScenarioRunVerdict {
    match source {
        ActionPlanResultVerdict::Running => ScenarioRunVerdict::Running,
        ActionPlanResultVerdict::Passed => ScenarioRunVerdict::Passed,
        ActionPlanResultVerdict::Failed => ScenarioRunVerdict::Failed,
        ActionPlanResultVerdict::Cancelled => ScenarioRunVerdict::Cancelled,
    }
}

fn sha256(text: &str) -> String {
    Sha256::digest(text.as_bytes()).iter().fold(String::new(), |mut hex, byte| {
        // Writing to a `String` cannot fail.
        let _ = write!(hex, "{byte:02x}");
        hex
    })
}

/// Fields of a snapshot that name its own structure (kinds, identifiers of the read, references
/// between elements), never text a person sees. A short common secret (`text`, `app`) must not
/// rewrite them: the file would no longer say what the element was. Any other field is masked, so
/// a field not listed here can never let a secret out.
/// `elementId` and `parentElementId` are always `node-<number>`, built in one place for every
/// platform, so they never hold a label, a value or an app identifier.
const STRUCTURAL_FIELDS: &[&str] = &[
    "snapshotId",
    "projection",
    "deviceId",
    "applicationId",
    "sessionId",
    "quality",
    "readiness",
    "elementId",
    "parentElementId",
    "role",
    "platformRole",
    "clippedFields",
    "offscreen",
    "side",
];

/// Hides every secret in the texts of a JSON value, except the snapshot's structural fields. Keys,
/// numbers and flags are never touched.
fn mask_texts(value: &mut serde_json::Value, mask: &SecretMask) {
    use serde_json::Value;
    match value {
        Value::String(text) => *text = mask.apply(text),
        Value::Array(values) => values.iter_mut().for_each(|value| mask_texts(value, mask)),
        Value::Object(entries) => {
            for (key, entry) in entries.iter_mut() {
                if STRUCTURAL_FIELDS.contains(&key.as_str()) && is_plain_text(entry) {
                    continue;
                }
                mask_texts(entry, mask);
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

/// A string, or a list of strings: the shape of a kind, an identifier or a list of kinds.
fn is_plain_text(value: &serde_json::Value) -> bool {
    match value {
        serde_json::Value::String(_) => true,
        serde_json::Value::Array(values) => values.iter().all(serde_json::Value::is_string),
        _ => false,
    }
}

/// The arguments with every secret inside their texts hidden.
fn masked_object(arguments: &ToolCallObject, mask: &SecretMask) -> ToolCallObject {
    arguments.iter().map(|(key, value)| (key.clone(), masked(value, mask))).collect()
}

fn masked(value: &ToolCallValue, mask: &SecretMask) -> ToolCallValue {
    if mask.is_empty() {
        return value.clone();
    }
    match value {
        ToolCallValue::String(text) => ToolCallValue::String(mask.apply(text)),
        ToolCallValue::Array(values) => ToolCallValue::Array(values.iter().map(|value| masked(value, mask)).collect()),
        ToolCallValue::Object(values) => ToolCallValue::Object(masked_object(values, mask)),
        ToolCallValue::Null
        | ToolCallValue::Bool(_)
        | ToolCallValue::Integer(_)
        | ToolCallValue::Unsigned(_)
        | ToolCallValue::Number(_) => value.clone(),
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn a_secret_with_characters_json_escapes_is_hidden_in_every_text() {
        let secret = "pa\"ss\\word\nñ";
        let mask = SecretMask::new([secret]);
        let mut value = json!({ "label": format!("Password {secret}"), "children": [{ "value": secret }], "count": 2 });

        mask_texts(&mut value, &mask);

        let written = serde_json::to_string(&value).unwrap();
        assert!(!written.contains("ss\\\\w") && !written.contains('ñ'), "{written}");
        assert_eq!(value["label"], "Password ••••");
        assert_eq!(value["children"][0]["value"], "••••");
        assert_eq!(value["count"], 2);
    }

    #[test]
    fn a_short_or_numeric_secret_never_changes_keys_or_numbers() {
        let mask = SecretMask::new(["100", "width"]);
        let mut value = json!({ "width": 100, "label": "width 100" });

        mask_texts(&mut value, &mask);

        assert_eq!(value, json!({ "width": 100, "label": "•••• ••••" }));
    }

    #[test]
    fn a_common_secret_never_rewrites_what_an_element_is() {
        let mask = SecretMask::new(["text", "app", "Button"]);
        let mut value = json!({
            "applicationId": "com.example.app",
            "snapshotId": "snapshot-app",
            "elements": [{
                "elementId": "node-1", "role": "text", "platformRole": "Button",
                "label": "Button with app text", "clippedFields": ["label"], "offscreen": "below"
            }]
        });

        mask_texts(&mut value, &mask);

        assert_eq!(value["applicationId"], "com.example.app");
        assert_eq!(value["snapshotId"], "snapshot-app");
        let element = &value["elements"][0];
        assert_eq!(
            (&element["elementId"], &element["role"], &element["platformRole"]),
            (&json!("node-1"), &json!("text"), &json!("Button"))
        );
        assert_eq!(element["label"], "•••• with •••• ••••");
        assert_eq!(element["clippedFields"], json!(["label"]));
        assert_eq!(element["offscreen"], "below");
    }
}
