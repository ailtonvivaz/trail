//! The runner on a real Session over the fake adapter: one app with a "Continue" button. The plans
//! are built here as the daemon would map the file; the executor's own rules (implicit wait,
//! settle, codes) are tested beside the executor. The Session runs on a fake clock, advanced to the
//! exact instants the waits sleep until.

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_application::{
    ApplicationConnection, ApplicationDetails, ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{
    Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, DevicePlatform, SharedClock, TrailError,
    TrailErrorCode, TrailResult,
};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState};
use trail_runtime::{
    ApplicationTarget, CleanupFailure, DeviceSessionConnection, ElementInputAction, ElementQuery, ElementQueryFields,
    ElementWaitCondition, ElementWaitUntil, GenerationToken, InputAction, InputCompletionPolicy,
    InputCompletionPolicyFields, InputResolution, InputResolutionMethod, NormalizedPoint, PerceptionRole,
    PhysicalInputAction, PlatformActionResult, PlatformInputAction, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionClientKind,
    SessionOperationKind, SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport, SynchronizationMode,
    SynchronizationWaitRequest,
};
use trail_session::testing::{
    FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage,
    FakeStageFault,
};
use trail_session::{
    ActionPlan, ActionPlanApplicationOperation, ActionPlanStep, ActionPlanStepCall, ActionPlanStepResultCode,
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter,
};
use trail_workspace::{
    Scenario, ScenarioEnvironment, ScenarioEvidenceMode, ScenarioParser, ScenarioRun, ScenarioRunDevice,
    ScenarioRunRequest, ScenarioRunStepVerdict as StepVerdict, ScenarioRunStore, ScenarioRunVerdict, ScenarioRunner,
};

const APPLICATION: &str = "com.example.app";

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
    store: ScenarioRunStore,
    clock: Arc<FakeRuntimeClock>,
    _root: tempfile::TempDir,
}

fn device(platform: DevicePlatform) -> DeviceDescriptor {
    let namespace = match platform {
        DevicePlatform::Ios => DeviceNamespace::IosSimulator,
        DevicePlatform::Android => DeviceNamespace::AndroidEmulator,
    };
    let id = DeviceId::new(namespace, "scenario-device").unwrap();
    let mut device = DeviceDescriptorInit::new(id, "Scenario Device", "Fake", DeviceObservedState::Started, 1);
    device.boot_identity = Some("boot-scenario".to_owned());
    DeviceDescriptor::new(device).unwrap()
}

fn runtime(adapter: Arc<dyn SessionAdapter>, clock: Arc<FakeRuntimeClock>) -> Arc<RuntimeCoordinator> {
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-scenario", vec![adapter]);
    configuration.clock = clock as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    RuntimeCoordinator::new(configuration).unwrap()
}

fn fixture() -> Fixture {
    let device = device(DevicePlatform::Ios);
    let viewport = ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap();
    let geometry =
        ScreenGeometry::new(viewport, Some(ScreenPixelSize::new(200, 400).unwrap()), 2.0, None, None, None).unwrap();
    let root = PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "Application", viewport, true);
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "Button",
        ScreenRect::new(10.0, 20.0, 80.0, 44.0).unwrap(),
        true,
    );
    button.accessibility_identifier = Some("primary".to_owned());
    button.label = Some("Continue".to_owned());
    let observation = PlatformPerceptionObservation::new(APPLICATION, geometry, vec![root, button]);
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    png.extend(*b"IHDR");
    png.extend([0, 0, 0, 200, 0, 0, 1, 144]);
    let screenshot = PlatformScreenshot::new(png, geometry, "a".repeat(64)).unwrap();
    let output = FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION.to_owned(), observation)]));
    let input = FakeInputFixture::with_operation(|action| {
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        if let PlatformInputAction::Element(element) = action {
            resolution = InputResolution::new(InputResolutionMethod::NativeElement);
            resolution.target = Some(element.target().clone());
        }
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches: Vec::new(),
        })
    });
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        Some(input),
        None,
    ));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let root = tempfile::tempdir().unwrap();
    Fixture {
        device,
        runtime: runtime(adapter.clone(), clock.clone()),
        adapter,
        store: ScenarioRunStore::new(root.path()),
        clock,
        _root: root,
    }
}

impl Fixture {
    /// How many times the device was asked for `stage`.
    fn reads(&self, stage: FakeSessionStage) -> usize {
        self.adapter.recorded_events().into_iter().filter(|event| event.stage == stage).count()
    }

    fn inputs(&self) -> Vec<String> {
        self.adapter
            .recorded_events()
            .into_iter()
            .filter(|event| event.stage == FakeSessionStage::Input)
            .map(|event| event.detail)
            .collect()
    }

    /// Runs `plan`, moving the Session clock to each of `milliseconds` in turn once a wait sleeps
    /// until exactly that instant: the list is the Run's timeline.
    async fn run(
        &self,
        scenario: &Scenario,
        plan: ActionPlan,
        env: &[(&str, &str)],
        milliseconds: &[u64],
    ) -> (ScenarioRun, Vec<ScenarioRun>) {
        self.run_recording(ScenarioEvidenceMode::default(), scenario, plan, env, milliseconds).await
    }

    async fn run_recording(
        &self,
        evidence: ScenarioEvidenceMode,
        scenario: &Scenario,
        plan: ActionPlan,
        env: &[(&str, &str)],
        milliseconds: &[u64],
    ) -> (ScenarioRun, Vec<ScenarioRun>) {
        let runner = ScenarioRunner::new(self.store.clone(), self.clock.clone() as SharedClock);
        let provided: BTreeMap<String, String> =
            env.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect();
        let request = ScenarioRunRequest {
            run_id: "11111111-2222-4333-8444-555555555555".to_owned(),
            scenario: scenario.clone(),
            file_name: "runner.trail".to_owned(),
            source: "source".to_owned(),
            environment: ScenarioEnvironment::new(scenario, &provided).unwrap(),
            device: ScenarioRunDevice {
                id: self.device.device_id.as_str().to_owned(),
                platform: self.device.device_id.namespace().platform(),
                name: Some("Fake".to_owned()),
            },
            started_by: None,
            plan,
            evidence,
        };
        let published = Arc::new(Mutex::new(Vec::new()));
        let clock = self.clock.clone();
        let instants = milliseconds.to_vec();
        let advancing = tokio::spawn(async move {
            for instant in instants {
                clock.advance_to_sleep_until(instant * 1_000_000).await;
            }
        });
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "scenario-runner",
            "scenario.run",
            "scenario-runner",
            None,
        )
        .unwrap();
        let run = self
            .runtime
            .with_session(&self.device.device_id, &owner, SessionOperationKind::Change, |access| {
                let (runner, request, published) = (runner.clone(), request.clone(), published.clone());
                async move {
                    let run = runner
                        .run(&request, &access, &CancellationToken::new(), |run| {
                            published.lock().unwrap_or_else(PoisonError::into_inner).push(run);
                            async {}
                        })
                        .await;
                    Ok(run)
                }
            })
            .await
            .unwrap();
        advancing.abort();
        let published = published.lock().unwrap_or_else(PoisonError::into_inner).clone();
        (run, published)
    }
}

fn parse(body: &str) -> Scenario {
    ScenarioParser::parse(&format!("name: Runner\napp: {APPLICATION}\n{body}")).unwrap()
}

fn tap(label: &str, index: usize) -> ActionPlanStep {
    let action = InputAction::Element(Box::new(ElementInputAction::Tap {
        application: ApplicationTarget::identifier(APPLICATION).unwrap(),
        query: ElementQuery::new(ElementQueryFields { label: Some(label.to_owned()), ..Default::default() }).unwrap(),
    }));
    ActionPlanStep::new(
        index,
        "tap",
        format!("tap \"{label}\""),
        ActionPlanStepCall::Input { action, completion: None, scroll_into_view: false, expect_screen_reader: None },
    )
}

fn assertion(value: &str, index: usize) -> ActionPlanStep {
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Element);
    fields.application_id = Some(APPLICATION.to_owned());
    fields.timeout_milliseconds = Some(200);
    fields.poll_interval_milliseconds = Some(50);
    fields.quiet_window_milliseconds = Some(100);
    let query = ElementQuery::new(ElementQueryFields { value: Some(value.to_owned()), ..Default::default() }).unwrap();
    let request = SynchronizationWaitRequest::new(
        Some(APPLICATION.to_owned()),
        InputCompletionPolicy::new(fields).unwrap(),
        None,
        None,
        Some(ElementWaitCondition::new(query, ElementWaitUntil::Appears, None).unwrap()),
    )
    .unwrap();
    ActionPlanStep::new(index, "assert_element", "assert_element", ActionPlanStepCall::AssertElement(request))
}

/// Like `assertion`, but finds the element by its label.
fn label_assertion(label: &str, index: usize) -> ActionPlanStep {
    let mut step = assertion("placeholder", index);
    let ActionPlanStepCall::AssertElement(request) = &mut step.call else { unreachable!() };
    let query = ElementQuery::new(ElementQueryFields { label: Some(label.to_owned()), ..Default::default() }).unwrap();
    request.element = Some(ElementWaitCondition::new(query, ElementWaitUntil::Appears, None).unwrap());
    step
}

fn verdicts(run: &ScenarioRun) -> Vec<StepVerdict> {
    run.steps.iter().map(|step| step.verdict).collect()
}

fn run_file(store: &ScenarioRunStore, run: &ScenarioRun) -> PathBuf {
    store.directory(&run.id).join(ScenarioRunStore::RUN_FILE)
}

#[tokio::test]
async fn steps_run_in_order_the_first_failure_skips_the_rest_and_each_step_leaves_evidence() {
    let fixture = fixture();
    let scenario = parse(
        "steps:\n  - tap: { query: Continue }\n  - assert_element: { query: Continue, until: appears }\n  \
         - assert_element: { query: Missing, until: appears }\n  - tap: { query: Done }\n",
    );
    let plan =
        ActionPlan::new(vec![tap("Continue", 0), assertion("Continue", 1), assertion("Missing", 2), tap("Done", 3)]);
    // The tap: its target read at 0 and 100 ms; the screen never changes, so its settle polls every
    // 100 ms until its 10 s deadline. "Continue" appears at the first read; "Missing" is polled
    // every 50 ms until its 200 ms deadline.
    let mut timeline: Vec<u64> = (1..=101).map(|step| step * 100).collect();
    timeline.extend([10_150, 10_200, 10_250, 10_300]);
    let (run, published) = fixture.run(&scenario, plan, &[], &timeline).await;

    use StepVerdict::{Failed, Passed, Skipped};
    assert_eq!(run.verdict, ScenarioRunVerdict::Failed);
    assert_eq!(verdicts(&run), [Passed, Passed, Failed, Skipped]);
    let tools: Vec<&str> = run.steps.iter().map(|step| step.tool.as_str()).collect();
    assert_eq!(tools, ["tap", "assert_element", "assert_element", "tap"]);
    assert_eq!(fixture.inputs(), ["element:tap"]);
    assert_eq!(run.steps[2].code.as_deref(), Some(ActionPlanStepResultCode::ASSERTION_FAILED));
    let evidence = |index: usize| run.steps[index].evidence.clone().unwrap_or_default();
    // A step that passed keeps the screen it read and takes no picture; the one that failed gets
    // a fresh screenshot and snapshot.
    assert_eq!(evidence(0).screenshot, None);
    assert_eq!(evidence(0).snapshot.as_deref(), Some("steps/000-snapshot.json"));
    assert_eq!(evidence(1).screenshot, None);
    assert_eq!(evidence(1).snapshot.as_deref(), Some("steps/001-snapshot.json"));
    assert_eq!(evidence(2).screenshot.as_deref(), Some("steps/002-screenshot.png"));
    assert_eq!(evidence(2).snapshot.as_deref(), Some("steps/002-snapshot.json"));
    assert_eq!(run.steps[3].evidence, None);
    assert_eq!(run.steps[0].line, Some(4));
    assert!(run.steps[0].duration_milliseconds.is_some());
    assert!(run.finished_at.is_some());
    // Every change reached the observer, ending on the final Run.
    assert_eq!(published.first().unwrap().verdict, ScenarioRunVerdict::Running);
    assert_eq!(published.last().unwrap(), &run);
    // run.json is the same Run.
    let stored = fixture.store.read(&run.id).unwrap();
    assert_eq!(stored.verdict, run.verdict);
    assert_eq!(stored.steps, run.steps);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_unconfirmed_tap_is_sent_once_and_stays_uncertain_when_the_run_is_read() {
    let fixture = fixture();
    let lost = TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "Lost after dispatch.");
    fixture.adapter.set_fault(Some(FakeStageFault::new(lost.clone())), FakeSessionStage::Input);
    let scenario = parse("steps:\n  - tap: { query: Continue }\n  - tap: { query: Continue }\n");
    let plan = ActionPlan::new(vec![tap("Continue", 0), tap("Continue", 1)]);
    let (run, published) = fixture.run(&scenario, plan, &[], &[100]).await;
    fixture.runtime.shutdown().await;

    assert_eq!(run.verdict, ScenarioRunVerdict::Failed);
    assert_eq!(verdicts(&run), [StepVerdict::Failed, StepVerdict::Skipped]);
    assert_eq!(run.steps[0].code.as_deref(), Some(lost.code.as_str()));
    assert_eq!([run.steps[0].effect_uncertain, run.steps[1].effect_uncertain], [Some(true), None]);
    assert_eq!(published.last().unwrap(), &run);
    let stored = ScenarioRunStore::new(fixture.store.root.clone()).read(&run.id).unwrap();
    assert_eq!(stored.steps, run.steps);
    assert_eq!(fixture.inputs(), ["element:tap"]);
}

#[tokio::test]
async fn a_secret_never_reaches_run_json() {
    let fixture = fixture();
    let scenario = parse(
        "vars:\n  PASSWORD: { secret: true }\nsteps:\n  - assert_element: { query: \"${PASSWORD}\", until: appears }\n",
    );
    let mut step = assertion("hunter2", 0);
    step.summary = "assert_element \"hunter2\"".to_owned();
    let env = [("PASSWORD", "hunter2")];
    let (run, _) = fixture.run(&scenario, ActionPlan::new(vec![step]), &env, &[50, 100, 150, 200]).await;

    assert_eq!(run.steps[0].verdict, StepVerdict::Failed);
    let json = fs::read_to_string(run_file(&fixture.store, &run)).unwrap();
    assert!(!json.contains("hunter2"), "{json}");
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_platform_mismatch_fails_the_run_before_any_step() {
    let fixture = fixture();
    let scenario = parse("platform: android\nsteps:\n  - tap: { query: Continue }\n");
    let (run, _) = fixture.run(&scenario, ActionPlan::new(vec![tap("Continue", 0)]), &[], &[]).await;

    assert_eq!(run.verdict, ScenarioRunVerdict::Failed);
    assert_eq!(run.error.unwrap().code, TrailErrorCode::InvalidArgument.as_str());
    assert_eq!(run.steps.iter().map(|step| step.verdict).collect::<Vec<_>>(), [StepVerdict::Skipped]);
    assert!(fixture.inputs().is_empty());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_scenario_that_erases_app_data_on_a_virtual_device_runs_without_a_confirmation() {
    let mut fixture = fixture();
    let applications = Arc::new(Applications::default());
    fixture.device = device(DevicePlatform::Android);
    let adapter = Arc::new(ApplicationAdapter { device: fixture.device.clone(), connection: applications.clone() });
    fixture.runtime = runtime(adapter, fixture.clock.clone());
    let scenario = parse(
        "steps:\n  - launch_app: {}\n  - erase_app: { operation: clear_data, applicationId: com.example.other }\n",
    );
    let launch = ActionPlanApplicationOperation::Launch(
        Some(APPLICATION.to_owned()),
        ApplicationLaunchOptions { relaunch: false, arguments: Vec::new() },
    );
    let clear = ActionPlanApplicationOperation::ClearData(Some("com.example.other".to_owned()));
    let plan = ActionPlan::new(vec![
        ActionPlanStep::new(0, "launch_app", "launch_app", ActionPlanStepCall::Application(launch)),
        ActionPlanStep::new(1, "erase_app", "erase_app clear_data", ActionPlanStepCall::Application(clear)),
    ]);
    let (run, _) = fixture.run(&scenario, plan, &[], &[]).await;

    assert_eq!(run.verdict, ScenarioRunVerdict::Passed, "{run:?}");
    assert_eq!(verdicts(&run), [StepVerdict::Passed, StepVerdict::Passed]);
    let events = applications.0.lock().unwrap_or_else(PoisonError::into_inner).clone();
    assert_eq!(events, ["launch com.example.app", "clear com.example.other"]);
    fixture.runtime.shutdown().await;
}

#[derive(Default)]
struct Applications(Mutex<Vec<String>>);

impl Applications {
    fn record(&self, event: String) -> TrailResult<()> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).push(event);
        Ok(())
    }
}

fn unused() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Unsupported application operation.")
}

struct Connection(Arc<Applications>);

impl Capabilities for Connection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn ApplicationConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for Connection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl ApplicationConnection for Connection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Ok(Vec::new())
    }

    async fn application_icon(&self, _: &str) -> TrailResult<ApplicationIcon> {
        Err(unused())
    }

    async fn install_application(&self, _: &Path) -> TrailResult<Option<String>> {
        Err(unused())
    }

    async fn uninstall_application(&self, _: &str) -> TrailResult<()> {
        Err(unused())
    }

    async fn launch_application(&self, application_id: &str, _: ApplicationLaunchOptions) -> TrailResult<()> {
        self.0.record(format!("launch {application_id}"))
    }

    async fn activate_application(&self, _: &str) -> TrailResult<()> {
        Err(unused())
    }

    async fn terminate_application(&self, _: &str) -> TrailResult<()> {
        Err(unused())
    }

    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        Err(unused())
    }

    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        Err(unused())
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.0.record(format!("clear {application_id}"))
    }

    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(unused())
    }

    async fn open_application_url(&self, _: &str) -> TrailResult<()> {
        Err(unused())
    }
}

struct ApplicationAdapter {
    device: DeviceDescriptor,
    connection: Arc<Applications>,
}

impl Capabilities for ApplicationAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for ApplicationAdapter {
    fn adapter_id(&self) -> String {
        "scenario-application".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for ApplicationAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, _: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _: &DeviceDescriptor,
        _: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(Arc::new(Connection(self.connection.clone())))
    }

    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

#[tokio::test]
async fn a_run_that_passes_takes_no_screenshot_and_reads_the_screen_no_more_than_its_steps_do() {
    let plan = || ActionPlan::new(vec![assertion("Continue", 0), assertion("Continue", 1)]);
    let scenario = parse(
        "steps:\n  - assert_element: { query: Continue, until: appears }\n  - assert_element: { query: Continue, until: appears }\n",
    );

    let fixture = fixture();
    let (run, _) = fixture.run(&scenario, plan(), &[], &[]).await;
    assert_eq!(run.verdict, ScenarioRunVerdict::Passed);
    assert_eq!(run.evidence_mode, Some(ScenarioEvidenceMode::Failure));
    let (screenshots, readings) =
        (fixture.reads(FakeSessionStage::Screenshot), fixture.reads(FakeSessionStage::Perception));
    assert_eq!(screenshots, 0);
    for (index, step) in run.steps.iter().enumerate() {
        let evidence = step.evidence.clone().unwrap();
        assert_eq!(evidence.screenshot, None);
        assert_eq!(evidence.snapshot, Some(format!("steps/{index:03}-snapshot.json")));
        let file = fixture.store.directory(&run.id).join(evidence.snapshot.unwrap());
        assert!(fs::read_to_string(file).unwrap().contains("Continue"));
    }
    fixture.runtime.shutdown().await;

    // `all` is what Runs did before: a fresh screenshot and a fresh read after every step.
    let fixture = self::fixture();
    let (run, _) = fixture.run_recording(ScenarioEvidenceMode::All, &scenario, plan(), &[], &[]).await;
    assert_eq!(run.evidence_mode, Some(ScenarioEvidenceMode::All));
    assert_eq!(fixture.reads(FakeSessionStage::Screenshot), 2);
    assert_eq!(fixture.reads(FakeSessionStage::Perception), readings + 2);
    for (index, step) in run.steps.iter().enumerate() {
        let evidence = step.evidence.clone().unwrap();
        assert_eq!(evidence.screenshot, Some(format!("steps/{index:03}-screenshot.png")));
        assert_eq!(evidence.snapshot, Some(format!("steps/{index:03}-snapshot.json")));
    }
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_step_that_read_no_screen_has_no_evidence_and_no_error() {
    let fixture = fixture();
    let scenario = parse("steps:\n  - tap: { query: Continue }\n");
    // A tap by point that completes when dispatched reads no screen before or after.
    let action = InputAction::Physical(PhysicalInputAction::Tap { point: NormalizedPoint::new(0.5, 0.5).unwrap() });
    let step = ActionPlanStep::new(
        0,
        "tap",
        "tap",
        ActionPlanStepCall::Input {
            action,
            completion: Some(InputCompletionPolicy::dispatch()),
            scroll_into_view: false,
            expect_screen_reader: None,
        },
    );
    let (run, _) = fixture.run(&scenario, ActionPlan::new(vec![step]), &[], &[]).await;

    assert_eq!(run.verdict, ScenarioRunVerdict::Passed);
    assert_eq!(run.steps[0].evidence, None);
    assert_eq!(fixture.reads(FakeSessionStage::Screenshot), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failure_takes_a_new_screenshot_and_snapshot_and_the_steps_before_it_keep_the_screen_they_read() {
    let fixture = fixture();
    let scenario = parse(
        "steps:\n  - assert_element: { query: Continue, until: appears }\n  - assert_element: { query: Missing, until: appears }\n",
    );
    let plan = ActionPlan::new(vec![assertion("Continue", 0), assertion("Missing", 1)]);
    let (run, _) = fixture.run(&scenario, plan, &[], &[50, 100, 150, 200]).await;

    assert_eq!(verdicts(&run), [StepVerdict::Passed, StepVerdict::Failed]);
    let first = run.steps[0].evidence.clone().unwrap();
    assert_eq!((first.screenshot, first.snapshot.as_deref()), (None, Some("steps/000-snapshot.json")));
    let last = run.steps[1].evidence.clone().unwrap();
    assert_eq!(last.screenshot.as_deref(), Some("steps/001-screenshot.png"));
    assert_eq!(last.snapshot.as_deref(), Some("steps/001-snapshot.json"));
    assert_eq!(fixture.reads(FakeSessionStage::Screenshot), 1);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_secret_on_the_screen_is_hidden_in_the_snapshot_the_step_kept_and_in_a_fresh_one() {
    let scenario = parse(
        "vars:\n  PASSWORD: { secret: true }\nsteps:\n  - assert_element: { query: \"${PASSWORD}\", until: appears }\n",
    );
    let env = [("PASSWORD", "Continue")];
    for mode in [ScenarioEvidenceMode::Failure, ScenarioEvidenceMode::All] {
        let fixture = fixture();
        let plan = ActionPlan::new(vec![label_assertion("Continue", 0)]);
        let (run, _) = fixture.run_recording(mode, &scenario, plan, &env, &[]).await;

        assert_eq!(run.steps[0].verdict, StepVerdict::Passed);
        let name = run.steps[0].evidence.clone().unwrap().snapshot.unwrap();
        let snapshot = fs::read_to_string(fixture.store.directory(&run.id).join(name)).unwrap();
        assert!(!snapshot.contains("Continue"), "{mode:?}: {snapshot}");
        assert!(snapshot.contains("••••"), "{mode:?}: {snapshot}");
        fixture.runtime.shutdown().await;
    }
}

#[tokio::test]
async fn a_common_secret_leaves_the_snapshot_saying_what_each_element_is() {
    // "app" is inside the application id and "utt" inside the role "button" and the platform role "Button".
    let scenario = parse(
        "vars:\n  PIN: { secret: true }\n  HINT: { secret: true }\nsteps:\n  - assert_element: { query: \"${PIN}\", until: appears }\n",
    );
    let env = [("PIN", "app"), ("HINT", "utt")];
    for mode in [ScenarioEvidenceMode::Failure, ScenarioEvidenceMode::All] {
        let fixture = fixture();
        let plan = ActionPlan::new(vec![label_assertion("Continue", 0)]);
        let (run, _) = fixture.run_recording(mode, &scenario, plan, &env, &[]).await;

        let name = run.steps[0].evidence.clone().unwrap().snapshot.unwrap();
        let text = fs::read_to_string(fixture.store.directory(&run.id).join(name)).unwrap();
        let snapshot: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(snapshot["applicationId"], APPLICATION, "{mode:?}");
        let button = snapshot["elements"].as_array().unwrap().iter().find(|e| e["label"] == "Continue").unwrap();
        assert_eq!(
            (&button["role"], &button["platformRole"]),
            (&serde_json::json!("button"), &serde_json::json!("Button"))
        );
        fixture.runtime.shutdown().await;
    }
}

#[test]
fn a_run_written_before_the_evidence_choice_still_reads() {
    let root = tempfile::tempdir().unwrap();
    let store = ScenarioRunStore::new(root.path());
    let run = r#"{"id":"11111111-2222-4333-8444-555555555555","scenario":{"name":"Old","fileName":"old.trail","sha256":"a"},
        "device":{"id":"ios-simulator:one","platform":"ios"},"app":"com.example.app","startedAt":"2026-12-01T10:00:00Z",
        "verdict":"passed","steps":[{"index":0,"tool":"tap","summary":"tap","verdict":"passed",
        "evidence":{"screenshot":"steps/000-screenshot.png","snapshot":"steps/000-snapshot.json"}}]}"#;
    store.prepare("11111111-2222-4333-8444-555555555555").unwrap();
    fs::write(store.directory("11111111-2222-4333-8444-555555555555").join(ScenarioRunStore::RUN_FILE), run).unwrap();

    let read = store.read("11111111-2222-4333-8444-555555555555").unwrap();
    assert_eq!(read.evidence_mode, None);
    assert_eq!(read.steps[0].evidence.as_ref().unwrap().screenshot.as_deref(), Some("steps/000-screenshot.png"));
}
