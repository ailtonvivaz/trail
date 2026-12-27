use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_application::{
    ApplicationConnection, ApplicationDetails, ApplicationIcon, ApplicationIconUnavailableReason,
    ApplicationLaunchOptions, ApplicationOperation, ApplicationOperationReceipt, InstalledApplication,
};
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::testing::FakeStageBarrier;
use trail_session::{DeviceSessionAccess, RuntimeCoordinator, RuntimePolicy, SessionAdapter};

use crate::input_apps::common::capture_trail_error;
use crate::input_apps::support::{owner, runtime_with, started_device};

const PRIMARY: &str = "com.example.primary";
const SECONDARY: &str = "com.example.secondary";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Operation {
    List,
    Install,
    Uninstall,
    Launch,
    Activate,
    Terminate,
    Reset,
    OpenUrl,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Call {
    operation: Operation,
    application_id: Option<String>,
    artifact: Option<PathBuf>,
    launch_options: Option<ApplicationLaunchOptions>,
    opened_url: Option<String>,
}

impl Call {
    fn new(operation: Operation) -> Self {
        Self { operation, application_id: None, artifact: None, launch_options: None, opened_url: None }
    }

    fn on(operation: Operation, application_id: &str) -> Self {
        Self { application_id: Some(application_id.to_owned()), ..Self::new(operation) }
    }
}

#[derive(Default)]
struct ProviderState {
    applications: Vec<InstalledApplication>,
    calls: Vec<Call>,
    failures: HashMap<Operation, TrailError>,
    gates: HashMap<Operation, Arc<FakeStageBarrier>>,
    installed_application_id: Option<String>,
}

#[derive(Default)]
struct Provider(Mutex<ProviderState>);

impl Provider {
    fn recorded_calls(&self) -> Vec<Call> {
        self.0.lock().unwrap().calls.clone()
    }

    fn operations(&self) -> Vec<Operation> {
        self.recorded_calls().iter().map(|call| call.operation).collect()
    }

    fn set_failure(&self, error: Option<TrailError>, operation: Operation) {
        let mut state = self.0.lock().unwrap();
        match error {
            Some(error) => state.failures.insert(operation, error),
            None => state.failures.remove(&operation),
        };
    }

    fn set_installed_application_id(&self, application_id: Option<&str>) {
        self.0.lock().unwrap().installed_application_id = application_id.map(str::to_owned);
    }

    fn set_gate(&self, gate: Arc<FakeStageBarrier>, operation: Operation) {
        self.0.lock().unwrap().gates.insert(operation, gate);
    }

    async fn admit(&self, call: Call) -> TrailResult<()> {
        let (failure, gate) = {
            let mut state = self.0.lock().unwrap();
            let operation = call.operation;
            state.calls.push(call);
            (state.failures.get(&operation).cloned(), state.gates.get(&operation).cloned())
        };
        if let Some(gate) = gate {
            gate.arrive_and_wait().await;
        }
        failure.map_or(Ok(()), Err)
    }
}

struct Connection(Arc<Provider>);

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

fn not_used() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Not used by this test.")
}

#[async_trait]
impl ApplicationConnection for Connection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        self.0.admit(Call::new(Operation::List)).await?;
        Ok(self.0.0.lock().unwrap().applications.clone())
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::ProviderUnavailable)
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        let call = Call { artifact: Some(bundle.to_path_buf()), ..Call::new(Operation::Install) };
        self.0.admit(call).await?;
        Ok(self.0.0.lock().unwrap().installed_application_id.clone())
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.0.admit(Call::on(Operation::Uninstall, application_id)).await?;
        self.0.0.lock().unwrap().applications.retain(|application| application.application_id != application_id);
        Ok(())
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        let call = Call { launch_options: Some(options), ..Call::on(Operation::Launch, application_id) };
        self.0.admit(call).await
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        self.0.admit(Call::on(Operation::Activate, application_id)).await
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.0.admit(Call::on(Operation::Terminate, application_id)).await
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.0.admit(Call::on(Operation::Reset, application_id)).await
    }

    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        Err(not_used())
    }

    async fn clear_application_data(&self, _: &str) -> TrailResult<()> {
        Err(not_used())
    }

    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(not_used())
    }

    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        let call = Call { opened_url: Some(url.to_owned()), ..Call::new(Operation::OpenUrl) };
        self.0.admit(call).await
    }
}

struct Adapter {
    device: DeviceDescriptor,
    provider: Arc<Provider>,
    creation_count: AtomicUsize,
}

impl Capabilities for Adapter {}

#[async_trait]
impl DeviceDiscoveryProvider for Adapter {
    fn adapter_id(&self) -> String {
        "fake-application-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "The fake application device was not found."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.creation_count.fetch_add(1, Ordering::SeqCst);
        Ok(Arc::new(Connection(self.provider.clone())))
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
    provider: Arc<Provider>,
    adapter: Arc<Adapter>,
    runtime: Arc<RuntimeCoordinator>,
}

fn make_fixture(applications: Vec<InstalledApplication>) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "application-contract-device").unwrap();
    let device = started_device(&device_id, "application-contract-boot");
    let provider = Arc::new(Provider(Mutex::new(ProviderState { applications, ..ProviderState::default() })));
    let adapter = Arc::new(Adapter { device, provider: provider.clone(), creation_count: AtomicUsize::new(0) });
    let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;
    Fixture { device_id, provider, adapter, runtime }
}

async fn shutdown_clean(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.runtime.session_snapshots().is_empty());
}

fn application(application_id: &str, name: &str, is_system: bool) -> InstalledApplication {
    InstalledApplication::new(application_id, name, is_system, None, None, None).unwrap()
}

fn primary_and_secondary() -> Vec<InstalledApplication> {
    vec![application(PRIMARY, "Primary", false), application(SECONDARY, "Secondary", false)]
}

fn client_owner(suffix: &str, kind: SessionClientKind) -> SessionOwnerRequest {
    owner(kind, &format!("application-{suffix}"), "application.contract", &format!("application-correlation-{suffix}"))
}

fn test_client(suffix: &str) -> SessionOwnerRequest {
    client_owner(suffix, SessionClientKind::Test)
}

#[tokio::test]
async fn list_orders_user_applications_before_system_applications_then_by_name() {
    let fixture = make_fixture(vec![
        application("android.system.zulu", "Zulu", true),
        application(SECONDARY, "bravo", false),
        application("android.system.alpha", "Alpha", true),
        application(PRIMARY, "Alpha", false),
    ]);
    let list = fixture
        .runtime
        .with_session(&fixture.device_id, &test_client("list"), SessionOperationKind::Change, |access| async move {
            access.list_applications().await
        })
        .await
        .unwrap();

    let ids: Vec<&str> = list.applications.iter().map(|application| application.application_id.as_str()).collect();
    assert_eq!(ids, [PRIMARY, SECONDARY, "android.system.alpha", "android.system.zulu"]);
    assert_eq!(list.selected_application_id, None);
    assert_eq!(fixture.provider.recorded_calls(), [Call::new(Operation::List)]);
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn select_validates_installation_and_has_no_provider_side_effect() {
    let fixture = make_fixture(vec![application(PRIMARY, "Primary", false)]);
    fixture
        .runtime
        .with_session(&fixture.device_id, &test_client("select"), SessionOperationKind::Change, |access| async move {
            let receipt = access.select_application(PRIMARY).await?;
            assert_eq!(receipt.operation, ApplicationOperation::Select);
            assert_eq!(receipt.application_id.as_deref(), Some(PRIMARY));
            assert_eq!(receipt.selected_application_id.as_deref(), Some(PRIMARY));
            assert_eq!(receipt.sequence, 1);

            let error = capture_trail_error(access.select_application("com.example.missing")).await;
            assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);

            let list = access.list_applications().await?;
            assert_eq!(list.selected_application_id.as_deref(), Some(PRIMARY));
            Ok(())
        })
        .await
        .unwrap();

    let calls = fixture.provider.recorded_calls();
    assert_eq!(calls.len(), 3);
    assert!(calls.iter().all(|call| call.operation == Operation::List));
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn selection_is_the_fallback_and_survives_session_retirement_and_recreation() {
    let fixture = make_fixture(vec![application(PRIMARY, "Primary", false)]);
    let first = fixture
        .runtime
        .with_session(
            &fixture.device_id,
            &test_client("fallback-first"),
            SessionOperationKind::Change,
            |access| async move {
                let selected = access.select_application(PRIMARY).await?;
                let terminated = access.terminate_application(None).await?;
                Ok((selected, terminated))
            },
        )
        .await
        .unwrap();
    assert_eq!(first.0.generation, 1);
    assert_eq!(first.1.application_id.as_deref(), Some(PRIMARY));
    assert_eq!(first.1.selected_application_id.as_deref(), Some(PRIMARY));
    assert_eq!(first.1.sequence, 2);

    fixture.runtime.invalidate_session(
        &fixture.device_id,
        TrailError::new(TrailErrorCode::DeviceChanged, "Recreate the test Session."),
    );

    let replacement = fixture
        .runtime
        .with_session(
            &fixture.device_id,
            &test_client("fallback-replacement"),
            SessionOperationKind::Change,
            |access| async move { access.terminate_application(None).await },
        )
        .await
        .unwrap();
    assert_eq!(replacement.generation, 2);
    assert_ne!(replacement.session_id, first.0.session_id);
    assert_eq!(replacement.application_id.as_deref(), Some(PRIMARY));
    assert_eq!(replacement.selected_application_id.as_deref(), Some(PRIMARY));
    assert_eq!(replacement.sequence, 3);
    assert_eq!(fixture.adapter.creation_count.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.provider.operations(), [Operation::List, Operation::Terminate, Operation::Terminate]);
    shutdown_clean(&fixture).await;
}

#[derive(Debug, Clone, Copy)]
enum SelectingMutation {
    Launch,
    Activate,
    Reset,
}

impl SelectingMutation {
    const ALL: [Self; 3] = [Self::Launch, Self::Activate, Self::Reset];

    fn name(self) -> &'static str {
        match self {
            Self::Launch => "launch",
            Self::Activate => "activate",
            Self::Reset => "reset",
        }
    }

    fn provider_operation(self) -> Operation {
        match self {
            Self::Launch => Operation::Launch,
            Self::Activate => Operation::Activate,
            Self::Reset => Operation::Reset,
        }
    }

    fn receipt_operation(self) -> ApplicationOperation {
        match self {
            Self::Launch => ApplicationOperation::Launch,
            Self::Activate => ApplicationOperation::Activate,
            Self::Reset => ApplicationOperation::Reset,
        }
    }

    async fn perform(
        self,
        access: &DeviceSessionAccess,
        application_id: &str,
    ) -> TrailResult<ApplicationOperationReceipt> {
        match self {
            Self::Launch => access.launch_application(Some(application_id), ApplicationLaunchOptions::default()).await,
            Self::Activate => access.activate_application(Some(application_id)).await,
            Self::Reset => access.reset_application(Some(application_id)).await,
        }
    }
}

#[tokio::test]
async fn launch_activate_and_reset_select_only_after_provider_success() {
    for mutation in SelectingMutation::ALL {
        let fixture = make_fixture(primary_and_secondary());
        let owner = test_client(&format!("selecting-{}", mutation.name()));
        fixture
            .runtime
            .with_session(&fixture.device_id, &owner, SessionOperationKind::Change, |access| {
                let provider = fixture.provider.clone();
                async move {
                    access.select_application(PRIMARY).await?;
                    provider.set_failure(
                        Some(TrailError::new(
                            TrailErrorCode::CapabilityUnavailable,
                            "Injected application provider failure.",
                        )),
                        mutation.provider_operation(),
                    );

                    let error = capture_trail_error(mutation.perform(&access, SECONDARY)).await;
                    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
                    let selected = access.list_applications().await?.selected_application_id;
                    assert_eq!(selected.as_deref(), Some(PRIMARY));

                    provider.set_failure(None, mutation.provider_operation());
                    let receipt = mutation.perform(&access, SECONDARY).await?;
                    assert_eq!(receipt.operation, mutation.receipt_operation());
                    assert_eq!(receipt.application_id.as_deref(), Some(SECONDARY));
                    assert_eq!(receipt.selected_application_id.as_deref(), Some(SECONDARY));
                    let selected = access.list_applications().await?.selected_application_id;
                    assert_eq!(selected.as_deref(), Some(SECONDARY));
                    Ok(())
                }
            })
            .await
            .unwrap();

        let mutation_calls: Vec<Call> = fixture
            .provider
            .recorded_calls()
            .into_iter()
            .filter(|call| call.operation == mutation.provider_operation())
            .collect();
        assert_eq!(mutation_calls.len(), 2);
        assert!(mutation_calls.iter().all(|call| call.application_id.as_deref() == Some(SECONDARY)));
        shutdown_clean(&fixture).await;
    }
}

#[tokio::test]
async fn an_agents_launch_selects_the_app_for_the_peoples_view_a_failed_launch_and_other_mutations_do_not() {
    let fixture = make_fixture(primary_and_secondary());
    let person = client_owner("person", SessionClientKind::Desktop);
    let agent = client_owner("agent", SessionClientKind::Cli);
    let runtime = &fixture.runtime;
    let device_id = &fixture.device_id;
    runtime
        .with_session(device_id, &person, SessionOperationKind::Change, |access| async move {
            access.select_application(PRIMARY).await?;
            Ok(())
        })
        .await
        .unwrap();

    runtime
        .with_session(device_id, &agent, SessionOperationKind::Change, |access| {
            let provider = fixture.provider.clone();
            async move {
                provider.set_failure(
                    Some(TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "Injected application provider failure.",
                    )),
                    Operation::Launch,
                );
                let launch = access.launch_application(Some(SECONDARY), ApplicationLaunchOptions::default());
                let error = capture_trail_error(launch).await;
                assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
                provider.set_failure(None, Operation::Launch);
                Ok(())
            }
        })
        .await
        .unwrap();
    assert_eq!(runtime.selected_application_id(device_id, &person).as_deref(), Some(PRIMARY));

    runtime
        .with_session(device_id, &agent, SessionOperationKind::Change, |access| async move {
            access.select_application(SECONDARY).await?;
            Ok(())
        })
        .await
        .unwrap();
    assert_eq!(runtime.selected_application_id(device_id, &person).as_deref(), Some(PRIMARY));

    runtime
        .with_session(device_id, &agent, SessionOperationKind::Change, |access| async move {
            access.launch_application(Some(SECONDARY), ApplicationLaunchOptions::default()).await?;
            Ok(())
        })
        .await
        .unwrap();
    assert_eq!(runtime.selected_application_id(device_id, &person).as_deref(), Some(SECONDARY));
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn terminate_preserves_an_existing_selection_even_when_targeting_another_app() {
    let fixture = make_fixture(primary_and_secondary());
    fixture
        .runtime
        .with_session(
            &fixture.device_id,
            &test_client("terminate"),
            SessionOperationKind::Change,
            |access| async move {
                access.select_application(PRIMARY).await?;
                let receipt = access.terminate_application(Some(SECONDARY)).await?;
                assert_eq!(receipt.operation, ApplicationOperation::Terminate);
                assert_eq!(receipt.application_id.as_deref(), Some(SECONDARY));
                assert_eq!(receipt.selected_application_id.as_deref(), Some(PRIMARY));
                assert_eq!(receipt.sequence, 2);
                let selected = access.list_applications().await?.selected_application_id;
                assert_eq!(selected.as_deref(), Some(PRIMARY));
                Ok(())
            },
        )
        .await
        .unwrap();
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn uninstall_clears_the_selected_app_only_after_provider_success() {
    let fixture = make_fixture(vec![application(PRIMARY, "Primary", false)]);
    fixture
        .runtime
        .with_session(&fixture.device_id, &test_client("uninstall"), SessionOperationKind::Change, |access| {
            let provider = fixture.provider.clone();
            async move {
                access.select_application(PRIMARY).await?;
                provider.set_failure(
                    Some(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Injected uninstall failure.")),
                    Operation::Uninstall,
                );

                let error = capture_trail_error(access.uninstall_application(PRIMARY)).await;
                assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
                let after_failure = access.list_applications().await?;
                assert_eq!(after_failure.selected_application_id.as_deref(), Some(PRIMARY));
                let ids: Vec<&str> =
                    after_failure.applications.iter().map(|application| application.application_id.as_str()).collect();
                assert_eq!(ids, [PRIMARY]);

                provider.set_failure(None, Operation::Uninstall);
                let receipt = access.uninstall_application(PRIMARY).await?;
                assert_eq!(receipt.operation, ApplicationOperation::Uninstall);
                assert_eq!(receipt.selected_application_id, None);

                let after_success = access.list_applications().await?;
                assert_eq!(after_success.selected_application_id, None);
                assert!(after_success.applications.is_empty());
                Ok(())
            }
        })
        .await
        .unwrap();
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn install_receipt_names_the_installed_application_and_leaves_the_selection_alone() {
    let fixture = make_fixture(vec![application(PRIMARY, "Primary", false)]);
    fixture
        .runtime
        .with_session(&fixture.device_id, &test_client("install"), SessionOperationKind::Change, |access| {
            let provider = fixture.provider.clone();
            async move {
                access.select_application(PRIMARY).await?;
                let artifact = Path::new("/tmp/Secondary.app");

                provider.set_installed_application_id(Some(SECONDARY));
                let receipt = access.install_application(artifact).await?;
                assert_eq!(receipt.operation, ApplicationOperation::Install);
                assert_eq!(receipt.application_id.as_deref(), Some(SECONDARY));
                assert_eq!(receipt.selected_application_id.as_deref(), Some(PRIMARY));

                // A platform that cannot read the identifier still installs, with no ID.
                provider.set_installed_application_id(None);
                let unnamed = access.install_application(artifact).await?;
                assert_eq!(unnamed.application_id, None);
                Ok(())
            }
        })
        .await
        .unwrap();
    shutdown_clean(&fixture).await;
}

#[tokio::test]
async fn concurrent_application_mutations_execute_fifo_and_publish_ordered_receipts() {
    let fixture = make_fixture(Vec::new());
    let first_gate = Arc::new(FakeStageBarrier::new(false));
    fixture.provider.set_gate(first_gate.clone(), Operation::Launch);

    fixture
        .runtime
        .with_session(&fixture.device_id, &test_client("fifo"), SessionOperationKind::Change, |access| {
            let provider = fixture.provider.clone();
            let first_gate = first_gate.clone();
            async move {
                let first = tokio::spawn({
                    let access = access.clone();
                    async move { access.launch_application(Some(PRIMARY), ApplicationLaunchOptions::default()).await }
                });
                first_gate.wait_for_arrivals(1).await;

                let second_submitted = Arc::new(FakeStageBarrier::default());
                let second = tokio::spawn({
                    let access = access.clone();
                    let second_submitted = second_submitted.clone();
                    async move {
                        second_submitted.arrive_and_wait().await;
                        access.terminate_application(Some(SECONDARY)).await
                    }
                });
                second_submitted.wait_for_arrivals(1).await;
                tokio::task::yield_now().await;
                assert_eq!(provider.operations(), [Operation::Launch]);

                first_gate.open();
                let (first_receipt, second_receipt) = tokio::join!(first, second);
                let (first_receipt, second_receipt) = (first_receipt.unwrap()?, second_receipt.unwrap()?);
                assert_eq!([first_receipt.sequence, second_receipt.sequence], [1, 2]);
                assert_eq!(first_receipt.operation, ApplicationOperation::Launch);
                assert_eq!(second_receipt.operation, ApplicationOperation::Terminate);
                assert_eq!(first_receipt.session_id, second_receipt.session_id);
                assert_eq!(first_receipt.generation, second_receipt.generation);
                assert_eq!(first_receipt.selected_application_id.as_deref(), Some(PRIMARY));
                assert_eq!(second_receipt.selected_application_id.as_deref(), Some(PRIMARY));
                Ok(())
            }
        })
        .await
        .unwrap();

    assert_eq!(fixture.provider.operations(), [Operation::Launch, Operation::Terminate]);
    shutdown_clean(&fixture).await;
}
