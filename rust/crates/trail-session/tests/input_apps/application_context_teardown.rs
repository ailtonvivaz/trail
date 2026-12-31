use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::task::JoinHandle;
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextHealth, ApplicationContextObservationStream,
    ApplicationContextSnapshotStream, ApplicationDetails, ApplicationIcon, ApplicationIconUnavailableReason,
    ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventSender, SharedClock, TrailError,
    TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider};
use trail_runtime::{
    ApplicationContextFields, ApplicationContextObservation, ApplicationPresence, ApplicationRunState,
    ApplicationSurface, ApplicationTarget, CleanupFailure, DeviceSessionConnection, ElementGrounding,
    ElementInputAction, ElementQuery, ElementQueryFields, ElementWaitCondition, ElementWaitUntil, GenerationToken,
    InputAction, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputConnection,
    InputResolution, InputResolutionMethod, ObservationReference, PerceptionOutputConnection, PerceptionRequest,
    PerceptionRole, PerceptionScope, PlatformActionResult, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry, ScreenRect,
    ScrollDirection, ScrollRequest, SessionClientKind, SessionOperationKind, SessionOwnerRequest, SessionSetupFailure,
    SessionTeardownReport, SynchronizationMode, SynchronizationTerminal, SynchronizationWaitRequest,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeStageBarrier};
use trail_session::{
    DeviceSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter,
};

use crate::input_apps::common::capture_trail_error;
use crate::input_apps::support::{owner, started_device};

const TARGET: &str = "com.example.app";
const OTHER: &str = "com.example.other";

struct Connection {
    initial: ApplicationContextObservation,
    /// What a read of the context answers; `None` fails it.
    in_front: Mutex<Option<ApplicationContextObservation>>,
    events: EventSender<TrailResult<ApplicationContextObservation>>,
    stream: Mutex<Option<ApplicationContextObservationStream>>,
    terminations: Arc<AtomicUsize>,
    observers: FakeStageBarrier,
    shutdowns: FakeStageBarrier,
    shutdown_saw_drained_context: AtomicBool,
    reconciles: FakeStageBarrier,
    perception_scope: PerceptionScope,
    read_failures: Mutex<Vec<TrailError>>,
    dispatches: Mutex<Vec<String>>,
    value: Mutex<Option<String>>,
    reads: FakeStageBarrier,
}

impl Connection {
    fn new(initial: ApplicationContextObservation, perception_scope: PerceptionScope) -> Self {
        let (events, stream) = event_stream(Buffering::Unbounded);
        let terminations = Arc::new(AtomicUsize::new(0));
        let probe = terminations.clone();
        events.on_termination(move |_| {
            probe.fetch_add(1, Ordering::SeqCst);
        });
        Self {
            in_front: Mutex::new(Some(initial.clone())),
            initial,
            events,
            stream: Mutex::new(Some(stream)),
            terminations,
            observers: FakeStageBarrier::default(),
            shutdowns: FakeStageBarrier::default(),
            shutdown_saw_drained_context: AtomicBool::new(false),
            reconciles: FakeStageBarrier::default(),
            perception_scope,
            read_failures: Mutex::new(Vec::new()),
            dispatches: Mutex::new(Vec::new()),
            value: Mutex::new(None),
            reads: FakeStageBarrier::default(),
        }
    }

    fn stream_termination_count(&self) -> usize {
        self.terminations.load(Ordering::SeqCst)
    }

    fn fail_next_reads(&self, failures: Vec<TrailError>) {
        *self.read_failures.lock().unwrap() = failures;
    }

    fn emit(&self, fields: ApplicationContextFields) {
        self.events.send(Ok(ApplicationContextObservation::new(fields).unwrap()));
    }

    fn put_in_front(&self, fields: Option<ApplicationContextFields>) {
        *self.in_front.lock().unwrap() = fields.map(|fields| ApplicationContextObservation::new(fields).unwrap());
    }

    fn dispatches(&self) -> Vec<String> {
        self.dispatches.lock().unwrap().clone()
    }
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}

impl Capabilities for Connection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn ApplicationContextConnection>(|| self.clone())
            .offer::<dyn ApplicationConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for Connection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.shutdown_saw_drained_context.store(self.stream_termination_count() == 1, Ordering::SeqCst);
        self.events.finish();
        self.shutdowns.arrive_and_wait().await;
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl ApplicationContextConnection for Connection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.observers.arrive_and_wait().await;
        // One stream per connection: a later observer finds it over.
        Ok(self.stream.lock().unwrap().take().unwrap_or_else(|| event_stream(Buffering::Unbounded).1))
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.reconciles.arrive_and_wait().await;
        let in_front = self.in_front.lock().unwrap().clone();
        in_front.ok_or_else(|| unavailable("The device's service link failed."))
    }
}

#[async_trait]
impl ApplicationConnection for Connection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Ok(vec![
            InstalledApplication::new(OTHER, "Other", false, None, None, None)?,
            InstalledApplication::new(TARGET, "Target", false, None, None, None)?,
        ])
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::ProviderUnavailable)
    }

    async fn install_application(&self, _: &Path) -> TrailResult<Option<String>> {
        Err(unavailable("Install is unavailable in this fixture."))
    }

    async fn uninstall_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Uninstall is unavailable in this fixture."))
    }

    async fn launch_application(&self, application_id: &str, _: ApplicationLaunchOptions) -> TrailResult<()> {
        if self.initial.surface != ApplicationSurface::Application(application_id.to_owned()) {
            return Err(TrailError::new(TrailErrorCode::ApplicationNotInstalled, "Unknown app."));
        }
        Ok(())
    }

    async fn activate_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Activate is unavailable in this fixture."))
    }

    async fn terminate_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Terminate is unavailable in this fixture."))
    }

    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Reset is unavailable in this fixture."))
    }

    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        Err(unavailable("Not used by this test."))
    }

    async fn clear_application_data(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Not used by this test."))
    }

    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(unavailable("Not used by this test."))
    }

    async fn open_application_url(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("Open URL is unavailable in this fixture."))
    }
}

#[async_trait]
impl InputConnection for Connection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> Result<PlatformActionResult, TrailError> {
        let PlatformInputAction::Element(action) = request.action else {
            return Err(TrailError::new(TrailErrorCode::InputUnsupported, "Unexpected physical action."));
        };
        self.dispatches.lock().unwrap().push(action.application_id().to_owned());
        if let PlatformElementInputAction::Fill { text, .. } = &action {
            *self.value.lock().unwrap() = Some(text.clone());
        }
        let mut resolution = InputResolution::new(InputResolutionMethod::NativeElement);
        resolution.target = Some(action.target().clone());
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 0,
            touches: Vec::new(),
        })
    }
}

#[async_trait]
impl PerceptionOutputConnection for Connection {
    fn perception_scope(&self) -> PerceptionScope {
        self.perception_scope
    }

    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.reads.arrive_and_wait().await;
        {
            let mut failures = self.read_failures.lock().unwrap();
            if !failures.is_empty() {
                return Err(failures.remove(0));
            }
        }
        let frame = ScreenRect::new(0.0, 0.0, 320.0, 600.0)?;
        let mut field = PlatformPerceptionNode::new(
            1,
            Some(0),
            PerceptionRole::TextField,
            "TextField",
            ScreenRect::new(20.0, 80.0, 140.0, 50.0)?,
            true,
        );
        field.accessibility_identifier = Some("search".to_owned());
        field.label = Some("Search".to_owned());
        field.value = self.value.lock().unwrap().clone();
        field.focused = Some(true);
        Ok(PlatformPerceptionObservation::new(
            request.application_id.clone(),
            ScreenGeometry::new(frame, None, 2.0, None, None, None)?,
            vec![PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "App", frame, true), field],
        ))
    }
}

struct Adapter {
    device: DeviceDescriptor,
    connection: Arc<Connection>,
}

impl Capabilities for Adapter {}

#[async_trait]
impl DeviceDiscoveryProvider for Adapter {
    fn adapter_id(&self) -> String {
        "context-teardown-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected teardown test device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if device.device_id != self.device.device_id || token.device_id != device.device_id {
            return Err(SessionSetupFailure {
                error: TrailError::new(TrailErrorCode::DeviceChanged, "Unexpected teardown generation."),
                resource_absence_proven: true,
            });
        }
        Ok(self.connection.clone())
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

struct Fixture {
    device_id: DeviceId,
    connection: Arc<Connection>,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
}

fn context_fields(surface: ApplicationSurface, sequence: u64) -> ApplicationContextFields {
    ApplicationContextFields {
        surface,
        visible_application_ids: None,
        evidence: None,
        run_state: None,
        home_application_id: None,
        generation: 1,
        sequence,
        observed_at_monotonic_nanoseconds: sequence,
    }
}

fn make_fixture(
    idle_retention_nanoseconds: u64,
    clock: Arc<FakeRuntimeClock>,
    perception_scope: PerceptionScope,
) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "context-teardown").unwrap();
    let device = started_device(&device_id, "boot-context-teardown");
    let initial =
        ApplicationContextObservation::new(context_fields(ApplicationSurface::Application(TARGET.to_owned()), 1))
            .unwrap();
    let connection = Arc::new(Connection::new(initial, perception_scope));
    let adapter = Arc::new(Adapter { device, connection: connection.clone() });
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-context-teardown", vec![adapter]);
    configuration.policy = RuntimePolicy {
        idle_retention_nanoseconds,
        application_context_heartbeat_nanoseconds: 100,
        application_context_degraded_poll_nanoseconds: 20,
        ..RuntimePolicy::DEFAULT
    };
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    Fixture { device_id, connection, clock, runtime }
}

fn default_fixture(idle_retention_nanoseconds: u64) -> Fixture {
    make_fixture(idle_retention_nanoseconds, Arc::new(FakeRuntimeClock::new(0)), PerceptionScope::Application)
}

fn teardown_owner(suffix: &str) -> SessionOwnerRequest {
    owner(
        SessionClientKind::Test,
        &format!("context-teardown-{suffix}"),
        "application-context.teardown",
        &format!("correlation-{suffix}"),
    )
}

/// Runs `operation` on an agent's lease, then shuts the runtime down.
async fn with_agent_on<F, Fut>(clock: Arc<FakeRuntimeClock>, scope: PerceptionScope, operation: F)
where
    F: Fn(DeviceSessionAccess, Arc<Connection>) -> Fut,
    Fut: Future<Output = TrailResult<()>>,
{
    let fixture = make_fixture(100, clock, scope);
    let agent = owner(SessionClientKind::Cli, "task", "input", "c");
    fixture
        .runtime
        .with_session(&fixture.device_id, &agent, SessionOperationKind::Change, |access| {
            operation(access, fixture.connection.clone())
        })
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

async fn with_agent<F, Fut>(operation: F)
where
    F: Fn(DeviceSessionAccess, Arc<Connection>) -> Fut,
    Fut: Future<Output = TrailResult<()>>,
{
    with_agent_on(Arc::new(FakeRuntimeClock::new(0)), PerceptionScope::Application, operation).await;
}

async fn wait_for_no_sessions(runtime: &RuntimeCoordinator) {
    for _ in 0..256 {
        if runtime.session_snapshots().is_empty() {
            return;
        }
        tokio::task::yield_now().await;
    }
    assert!(runtime.session_snapshots().is_empty());
}

async fn wait_for_sequence(updates: &mut ApplicationContextSnapshotStream, sequence: u64) {
    while let Some(update) = updates.next().await {
        if update.sequence == Some(sequence) {
            break;
        }
    }
}

fn value_query(value: &str) -> ElementQuery {
    ElementQuery::new(ElementQueryFields { value: Some(value.to_owned()), ..ElementQueryFields::default() }).unwrap()
}

fn tap_request(suffix: u32, application: ApplicationTarget, value: &str, scroll_into_view: bool) -> InputActionRequest {
    InputActionRequest::new(
        format!("00000000-0000-0000-0000-{suffix:012}"),
        InputAction::Element(Box::new(ElementInputAction::Tap { application, query: value_query(value) })),
        InputCompletionPolicy::dispatch(),
        scroll_into_view,
        None,
        false,
    )
    .unwrap()
}

fn element_wait(value: &str, until: ElementWaitUntil) -> SynchronizationWaitRequest {
    SynchronizationWaitRequest::new(
        None,
        InputCompletionPolicy::new(InputCompletionPolicyFields::mode(SynchronizationMode::Element)).unwrap(),
        None,
        None,
        Some(ElementWaitCondition::new(value_query(value), until, None).unwrap()),
    )
    .unwrap()
}

fn scroll_request(until: Option<ElementWaitCondition>, within: Option<ElementQuery>) -> ScrollRequest {
    ScrollRequest::new(
        None,
        until,
        ScrollDirection::Auto,
        within,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
        None,
    )
    .unwrap()
}

fn appears(value: &str) -> ElementWaitCondition {
    ElementWaitCondition::new(value_query(value), ElementWaitUntil::Appears, None).unwrap()
}

/// What a read of the frontmost tree answers while SpringBoard still owns it.
fn home_screen_read() -> TrailError {
    TrailError::new(
        TrailErrorCode::ApplicationNotForeground,
        "The Home screen is in front of the requested application.",
    )
    .retryable(true)
}

#[tokio::test]
async fn application_selection_retargets_the_session_owned_context_before_returning() {
    let fixture = default_fixture(100);
    let (receipt, context) = fixture
        .runtime
        .with_session(
            &fixture.device_id,
            &teardown_owner("selection"),
            SessionOperationKind::Change,
            |access| async move {
                let receipt = access.select_application(TARGET).await?;
                let context = access.application_context_snapshot()?;
                Ok((receipt, context))
            },
        )
        .await
        .unwrap();

    assert_eq!(receipt.selected_application_id.as_deref(), Some(TARGET));
    assert_eq!(context.selected_application_id.as_deref(), Some(TARGET));
    let presence = context.application_presence.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Foreground);
    assert_eq!(presence.target_application_id.as_deref(), Some(TARGET));

    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
}

#[tokio::test]
async fn invalidating_a_session_while_its_application_context_starts_answers_each_waiter_once() {
    let fixture = default_fixture(100);
    // Holds the bootstrap reconcile, the suspension inside Session creation.
    fixture.connection.reconciles.close();
    let opening = tokio::spawn({
        let runtime = fixture.runtime.clone();
        let device_id = fixture.device_id.clone();
        async move { runtime.open_session(&device_id, &teardown_owner("creating")).await }
    });
    fixture.connection.reconciles.wait_for_arrivals(1).await;

    fixture.runtime.invalidate_session(
        &fixture.device_id,
        TrailError::new(TrailErrorCode::DeviceNotReady, "The device stopped outside Trail."),
    );
    fixture.connection.reconciles.open();

    let error = opening.await.unwrap().expect_err("An invalidated creation must not publish a Session");
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn runtime_shutdown_drains_application_context_tasks_before_connection_teardown() {
    let fixture = default_fixture(100);
    let handle = fixture.runtime.open_session(&fixture.device_id, &teardown_owner("shutdown")).await.unwrap();

    let mut snapshots = handle.access().observe_application_context().unwrap();
    let bootstrap = snapshots.next().await.unwrap();
    assert_eq!(bootstrap.surface, ApplicationSurface::Application(TARGET.to_owned()));
    fixture.connection.observers.wait_for_arrivals(1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    handle.close();

    let report = fixture.runtime.shutdown().await;

    assert!(report.cleanup_failures.is_empty());
    assert_eq!(fixture.connection.shutdowns.arrivals(), 1);
    assert!(fixture.connection.shutdown_saw_drained_context.load(Ordering::SeqCst));
    assert_eq!(fixture.connection.stream_termination_count(), 1);
    assert_eq!(fixture.clock.pending_sleeps(), 0);
    assert_eq!(snapshots.next().await.unwrap().health, ApplicationContextHealth::Stopped);
    assert_eq!(snapshots.next().await, None);
}

#[tokio::test]
async fn idle_retirement_drains_application_context_tasks_before_connection_teardown() {
    let fixture = default_fixture(1);
    let handle = fixture.runtime.open_session(&fixture.device_id, &teardown_owner("retirement")).await.unwrap();

    fixture.connection.observers.wait_for_arrivals(1).await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    handle.close();
    fixture.clock.advance_by(1);

    fixture.runtime.retire_idle_sessions();
    fixture.connection.shutdowns.wait_for_arrivals(1).await;
    wait_for_no_sessions(&fixture.runtime).await;

    assert_eq!(fixture.connection.shutdowns.arrivals(), 1);
    assert!(fixture.connection.shutdown_saw_drained_context.load(Ordering::SeqCst));
    assert_eq!(fixture.connection.stream_termination_count(), 1);
    assert_eq!(fixture.clock.pending_sleeps(), 0);
    assert_eq!(fixture.runtime.session_snapshots(), []);

    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
}

#[tokio::test]
async fn selections_survive_recreation_for_their_own_client_only() {
    let fixture = default_fixture(100);
    let runtime = &fixture.runtime;
    let device = &fixture.device_id;
    let first = owner(SessionClientKind::Cli, "one", "select", "a");
    let second = owner(SessionClientKind::Mcp, "two", "context", "b");
    runtime
        .with_session(device, &first, SessionOperationKind::Change, |access| async move {
            access.select_application(TARGET).await?;
            Ok(())
        })
        .await
        .unwrap();
    runtime.release_device_control(device);
    runtime
        .with_session(device, &second, SessionOperationKind::Change, |access| async move {
            assert_eq!(access.application_context_snapshot()?.selected_application_id, None);
            assert_eq!(access.list_applications().await?.selected_application_id, None);
            access.select_application(OTHER).await?;
            Ok(())
        })
        .await
        .unwrap();
    runtime.release_device_control(device);
    runtime.invalidate_session(device, TrailError::new(TrailErrorCode::DeviceChanged, "Reconnect"));
    runtime
        .with_session(device, &first, SessionOperationKind::Change, |access| async move {
            let context = access.application_context_snapshot()?;
            let apps = access.list_applications().await?;
            assert_eq!(context.selected_application_id.as_deref(), Some(TARGET));
            assert_eq!(apps.selected_application_id, context.selected_application_id);
            Ok(())
        })
        .await
        .unwrap();
    runtime.shutdown().await;
}

#[tokio::test]
async fn launch_once_then_read_tap_fill_scroll_and_wait_without_naming_the_app() {
    with_agent(|access, connection| async move {
        access.launch_application(Some(TARGET), ApplicationLaunchOptions::default()).await?;
        let snapshot = access.capture_perception_snapshot(None).await?;
        assert_eq!(snapshot.application_id, TARGET);
        access.perform_input(tap_request(1, ApplicationTarget::Foreground, "Search", true)).await?;
        let fill = InputActionRequest::new(
            "00000000-0000-0000-0000-000000000002",
            InputAction::Element(Box::new(ElementInputAction::Fill {
                application: ApplicationTarget::Foreground,
                query: value_query("Search"),
                text: "Ada".to_owned(),
            })),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            false,
        )?;
        access.perform_input(fill).await?;
        let scroll = access.scroll(scroll_request(Some(appears("Search")), None)).await?;
        assert_eq!(scroll.outcome.swipes, 0);
        let result = access.wait_for_synchronization(&element_wait("Search", ElementWaitUntil::Appears)).await?;
        assert_eq!(result.terminal, SynchronizationTerminal::Satisfied);
        let conflicting = InputActionRequest::new(
            "00000000-0000-0000-0000-000000000003",
            InputAction::Element(Box::new(ElementInputAction::Tap {
                application: ApplicationTarget::Foreground,
                query: value_query("Search"),
            })),
            InputCompletionPolicy::new(InputCompletionPolicyFields {
                application_id: Some(OTHER.to_owned()),
                ..InputCompletionPolicyFields::mode(SynchronizationMode::Change)
            })?,
            false,
            None,
            false,
        )?;
        let error = access
            .perform_input(conflicting)
            .await
            .expect_err("Dispatched despite a conflicting app in the completion policy");
        assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
        assert_eq!(connection.dispatches(), vec![TARGET.to_owned(), TARGET.to_owned()]);
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn another_app_has_focus_a_read_follows_it_and_an_implicit_action_or_absence_check_refuses_it() {
    with_agent(|access, connection| async move {
        access.select_application(OTHER).await?;
        let snapshot = access.capture_perception_snapshot(None).await?;
        assert_eq!(snapshot.application_id, TARGET);
        for (suffix, scroll) in [(1, false), (2, true)] {
            let request = tap_request(suffix, ApplicationTarget::Foreground, "Missing", scroll);
            let error = access.perform_input(request).await.expect_err("Dispatched into another app");
            assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
        }
        let wait = element_wait("Missing", ElementWaitUntil::Disappears);
        let error = access.wait_for_synchronization(&wait).await.expect_err("Accepted absence in another app");
        assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
        assert_eq!(connection.dispatches(), Vec::<String>::new());
        let application = ApplicationTarget::identifier(snapshot.application_id.clone())?;
        access.perform_input(tap_request(3, application, "Search", false)).await?;
        let context = access.application_context_snapshot()?;
        assert_eq!(context.selected_application_id.as_deref(), Some(OTHER));
        assert_eq!(connection.dispatches(), std::slice::from_ref(&snapshot.application_id));
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_change_during_a_read_cannot_prove_absence() {
    with_agent(|access, connection| async move {
        let mut updates = access.observe_application_context()?;
        connection.reads.close();
        let wait = tokio::spawn({
            let access = access.clone();
            async move { access.wait_for_synchronization(&element_wait("Missing", ElementWaitUntil::Disappears)).await }
        });
        connection.reads.wait_for_arrivals(1).await;
        let system = ApplicationSurface::SystemUi { owner: Some("com.example.system".to_owned()) };
        connection.emit(context_fields(system, 2));
        wait_for_sequence(&mut updates, 2).await;
        connection.reads.open();
        let result = wait.await.unwrap()?;
        assert_ne!(result.terminal, SynchronizationTerminal::Satisfied);
        assert_eq!(result.failure_code, Some(TrailErrorCode::ApplicationContextChanged));
        let overlay = access.capture_perception_snapshot(None).await?;
        assert_eq!(overlay.application_id, "com.example.system");
        capture_trail_error(access.perform_input(tap_request(1, ApplicationTarget::Foreground, "Search", false))).await;
        assert_eq!(connection.dispatches(), Vec::<String>::new());
        Ok(())
    })
    .await;
}

/// Runs `operation`, and while its first read of the screen is on its way ends the observation of
/// the context with an error, as a hiccup of the link does. From then on a read of the context
/// answers `in_front`.
async fn losing_the_context_reader<T, F, Fut>(
    access: &DeviceSessionAccess,
    connection: &Connection,
    in_front: Option<ApplicationContextFields>,
    operation: F,
) -> TrailResult<JoinHandle<T>>
where
    T: Send + 'static,
    F: FnOnce(DeviceSessionAccess) -> Fut,
    Fut: Future<Output = T> + Send + 'static,
{
    let mut updates = access.observe_application_context()?;
    connection.reads.close();
    let running = tokio::spawn(operation(access.clone()));
    connection.reads.wait_for_arrivals(1).await;
    connection.put_in_front(in_front);
    connection.events.send(Err(unavailable("The device's service link failed.")));
    while let Some(update) = updates.next().await {
        if update.health == ApplicationContextHealth::PullOnly {
            break;
        }
    }
    connection.reads.open();
    Ok(running)
}

fn target_in_front(sequence: u64) -> ApplicationContextFields {
    context_fields(ApplicationSurface::Application(TARGET.to_owned()), sequence)
}

#[tokio::test]
async fn a_context_that_loses_its_reader_ends_no_wait_read_or_scroll_of_the_app_still_in_front() {
    with_agent(|access, connection| async move {
        let wait = losing_the_context_reader(&access, &connection, Some(target_in_front(2)), |access| async move {
            access.wait_for_synchronization(&element_wait("Search", ElementWaitUntil::Appears)).await
        });
        let result = wait.await?.await.unwrap()?;
        assert_eq!((result.terminal, result.failure_code), (SynchronizationTerminal::Satisfied, None));
        Ok(())
    })
    .await;

    with_agent(|access, connection| async move {
        let read = losing_the_context_reader(&access, &connection, Some(target_in_front(2)), |access| async move {
            access.capture_perception_snapshot(None).await
        });
        assert_eq!(read.await?.await.unwrap()?.application_id, TARGET);
        Ok(())
    })
    .await;

    with_agent(|access, connection| async move {
        let scroll = losing_the_context_reader(&access, &connection, Some(target_in_front(2)), |access| async move {
            access.scroll(scroll_request(Some(appears("Search")), None)).await
        });
        assert_eq!(scroll.await?.await.unwrap()?.outcome.swipes, 0);
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_wait_goes_on_until_the_context_can_be_read_again() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    with_agent_on(clock.clone(), PerceptionScope::Application, |access, connection| {
        let clock = clock.clone();
        async move {
            let request = element_wait("Search", ElementWaitUntil::Appears);
            let poll = request.policy.poll_interval_nanoseconds();
            let wait = losing_the_context_reader(&access, &connection, None, |access| async move {
                access.wait_for_synchronization(&request).await
            })
            .await?;
            for _ in 0..100 {
                tokio::task::yield_now().await;
            }
            assert!(!wait.is_finished(), "ended without an answer about the app in front");

            connection.put_in_front(Some(target_in_front(2)));
            clock.advance_to_sleep_until(poll).await;
            let result = wait.await.unwrap()?;
            assert_eq!((result.terminal, result.failure_code), (SynchronizationTerminal::Satisfied, None));
            Ok(())
        }
    })
    .await;
}

#[tokio::test]
async fn another_app_found_in_front_once_the_context_is_read_again_ends_the_wait() {
    with_agent(|access, connection| async move {
        let other = context_fields(ApplicationSurface::Application(OTHER.to_owned()), 2);
        let wait = losing_the_context_reader(&access, &connection, Some(other), |access| async move {
            access.wait_for_synchronization(&element_wait("Search", ElementWaitUntil::Appears)).await
        });
        let result = wait.await?.await.unwrap()?;
        assert_eq!(result.terminal, SynchronizationTerminal::Failed);
        assert_eq!(result.failure_code, Some(TrailErrorCode::ApplicationContextChanged));
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_wait_whose_session_ends_says_so_and_not_that_the_focus_moved() {
    let fixture = default_fixture(100);
    let agent = owner(SessionClientKind::Cli, "task", "wait", "c");
    let handle = fixture.runtime.open_session(&fixture.device_id, &agent).await.unwrap();
    let request = element_wait("Missing", ElementWaitUntil::Appears);
    let poll = request.policy.poll_interval_nanoseconds();
    let wait = tokio::spawn({
        let access = handle.access().clone();
        async move { access.wait_for_synchronization(&request).await }
    });
    fixture.clock.wait_for_sleep_until(poll).await;

    fixture.runtime.invalidate_session(
        &fixture.device_id,
        TrailError::new(TrailErrorCode::DeviceNotReady, "The device was disconnected."),
    );
    wait_for_no_sessions(&fixture.runtime).await;
    fixture.clock.advance_to_sleep_until(poll).await;

    let result = wait.await.unwrap().unwrap();
    assert_eq!(result.terminal, SynchronizationTerminal::Failed);
    assert_eq!(result.failure_code, Some(TrailErrorCode::SessionStale));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn focus_changes_after_grounding_starts_and_before_a_tap() {
    with_agent(|access, connection| async move {
        let mut updates = access.observe_application_context()?;
        connection.reads.close();
        let action = tokio::spawn({
            let access = access.clone();
            async move { access.perform_input(tap_request(1, ApplicationTarget::Foreground, "Search", true)).await }
        });
        connection.reads.wait_for_arrivals(1).await;
        connection.emit(context_fields(ApplicationSurface::Application(OTHER.to_owned()), 2));
        wait_for_sequence(&mut updates, 2).await;
        connection.reads.open();
        assert!(action.await.unwrap().is_err(), "Tapped after the focus moved to another app");
        assert_eq!(connection.dispatches(), Vec::<String>::new());
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_visible_app_in_a_split_screen_may_lack_focus() {
    with_agent(|access, connection| async move {
        access.select_application(TARGET).await?;
        let mut updates = access.observe_application_context()?;
        connection.emit(ApplicationContextFields {
            visible_application_ids: Some(vec![OTHER.to_owned(), TARGET.to_owned()]),
            ..context_fields(ApplicationSurface::Application(OTHER.to_owned()), 2)
        });
        wait_for_sequence(&mut updates, 2).await;
        let snapshot = access.capture_perception_snapshot(None).await?;
        assert_eq!(snapshot.application_id, OTHER);
        capture_trail_error(access.scroll(scroll_request(Some(appears("Search")), None))).await;
        assert_eq!(connection.dispatches(), Vec::<String>::new());
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_wait_after_relaunch_starts_on_the_new_foreground_observation() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    let clock = Arc::new(FakeRuntimeClock::new(0));
    with_agent_on(clock.clone(), PerceptionScope::Application, |access, connection| {
        let clock = clock.clone();
        async move {
            let mut updates = access.observe_application_context()?;
            // The cache still shows the old process. A fresh read already sees Home.
            connection.put_in_front(Some(context_fields(ApplicationSurface::Home, 2)));
            connection.reads.close();
            let mut wait = tokio::spawn(async move {
                let options = ApplicationLaunchOptions { relaunch: true, ..Default::default() };
                access.launch_application(Some(TARGET), options).await?;
                let mut request = element_wait("Search", ElementWaitUntil::Appears);
                request.application_id = Some(TARGET.to_owned());
                access.wait_for_synchronization(&request).await
            });

            // Deliver the transition while launch is confirming, or during the first screen
            // read if launch accepted the old observation.
            tokio::select! {
                ended = &mut wait => panic!("Wait ended before the new process came forward: {ended:?}"),
                () = clock.wait_for_sleep_until(100_000_000) => {},
                () = connection.reads.wait_for_arrivals(1) => {},
            }
            connection.emit(context_fields(ApplicationSurface::Home, 2));
            wait_for_sequence(&mut updates, 2).await;
            connection.put_in_front(Some(target_in_front(3)));
            connection.emit(target_in_front(3));
            wait_for_sequence(&mut updates, 3).await;
            clock.advance_to(100_000_000);
            connection.reads.open();

            let result = wait.await.unwrap()?;
            assert_eq!((result.terminal, result.failure_code), (SynchronizationTerminal::Satisfied, None));
            Ok(())
        }
    })
    .await;
}

#[tokio::test]
async fn a_launch_returns_once_a_read_answers_for_the_app_not_while_the_home_screen_still_does() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    with_agent_on(clock.clone(), PerceptionScope::ForegroundSurface, |access, connection| {
        let clock = clock.clone();
        async move {
            connection.fail_next_reads(vec![home_screen_read(), home_screen_read()]);
            let launch = tokio::spawn({
                let access = access.clone();
                async move { access.launch_application(Some(TARGET), ApplicationLaunchOptions::default()).await }
            });
            clock.advance_to_sleep_until(100_000_000).await;
            clock.advance_to_sleep_until(200_000_000).await;
            let selected = launch.await.unwrap()?.selected_application_id;
            assert_eq!(selected.as_deref(), Some(TARGET));
            assert_eq!(connection.reads.arrivals(), 3);
            Ok(())
        }
    })
    .await;
}

#[tokio::test]
async fn a_launched_app_that_ends_before_it_can_be_read_stops_the_wait_and_the_next_read_says_it() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    with_agent_on(clock.clone(), PerceptionScope::ForegroundSurface, |access, connection| {
        let clock = clock.clone();
        async move {
            let mut updates = access.observe_application_context()?;
            connection.fail_next_reads(vec![home_screen_read()]);
            connection.reads.close();
            let launch = tokio::spawn({
                let access = access.clone();
                async move { access.launch_application(Some(TARGET), ApplicationLaunchOptions::default()).await }
            });
            connection.reads.wait_for_arrivals(1).await;
            connection.emit(ApplicationContextFields {
                run_state: Some(ApplicationRunState::new(
                    Default::default(),
                    [TARGET.to_owned()].into_iter().collect(),
                    true,
                )),
                ..context_fields(ApplicationSurface::Home, 2)
            });
            wait_for_sequence(&mut updates, 2).await;
            connection.reads.open();
            // The context is asked again for 1.5 s, in case it trails the relaunch.
            for tick in 1..=15 {
                clock.advance_to_sleep_until(tick * 100_000_000).await;
            }
            launch.await.unwrap()?;
            assert_eq!(connection.reads.arrivals(), 1);
            let request = PerceptionRequest::new(TARGET)?;
            let error = access.capture_perception_snapshot(Some(request)).await.expect_err("Read an app that ended");
            assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
            Ok(())
        }
    })
    .await;
}

#[tokio::test]
async fn a_read_failure_waiting_does_not_cure_leaves_the_launch_done() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    with_agent_on(clock, PerceptionScope::ForegroundSurface, |access, connection| async move {
        connection.fail_next_reads(vec![unavailable("No reader.")]);
        let receipt = access.launch_application(Some(TARGET), ApplicationLaunchOptions::default()).await?;
        assert_eq!(receipt.selected_application_id.as_deref(), Some(TARGET));
        assert_eq!(connection.reads.arrivals(), 1);
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn a_platform_that_reads_the_apps_own_tree_pays_no_read_in_a_launch() {
    with_agent(|access, connection| async move {
        access.launch_application(Some(TARGET), ApplicationLaunchOptions::default()).await?;
        assert_eq!(connection.reads.arrivals(), 0);
        Ok(())
    })
    .await;
}

#[tokio::test]
async fn an_element_reference_cannot_cross_a_native_generation() {
    with_agent(|access, connection| async move {
        let snapshot = access.capture_perception_snapshot(None).await?;
        let reference = ObservationReference {
            snapshot_id: snapshot.snapshot_id.clone(),
            device_id: access.device_id().clone(),
            application_id: snapshot.application_id.clone(),
            session_id: access.session_id().to_owned(),
            generation: access.generation() + 1,
            mutation_sequence: 0,
            semantic_fingerprint: "old".to_owned(),
        };
        let query = ElementQuery::new(ElementQueryFields {
            stable_id: Some("old".to_owned()),
            element_reference: Some("e1".to_owned()),
            reference_screen: Some(reference),
            ..ElementQueryFields::default()
        })?;
        let tap = InputActionRequest::new(
            "00000000-0000-0000-0000-000000000001",
            InputAction::Element(Box::new(ElementInputAction::Tap {
                application: ApplicationTarget::Foreground,
                query: query.clone(),
            })),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            false,
        )?;
        let error = access.perform_input(tap).await.expect_err("Accepted an old generation");
        assert_eq!(error.code, TrailErrorCode::TargetNotFound);
        let wait = SynchronizationWaitRequest::new(
            None,
            InputCompletionPolicy::new(InputCompletionPolicyFields::mode(SynchronizationMode::Element))?,
            None,
            None,
            Some(ElementWaitCondition::new(query.clone(), ElementWaitUntil::Disappears, None)?),
        )?;
        capture_trail_error(access.wait_for_synchronization(&wait)).await;
        capture_trail_error(access.scroll(scroll_request(None, Some(query)))).await;
        assert_eq!(connection.dispatches(), Vec::<String>::new());
        Ok(())
    })
    .await;
}
