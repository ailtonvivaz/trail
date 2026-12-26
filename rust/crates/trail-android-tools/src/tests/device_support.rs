//! A Session over a fake physical Android connection and the physical provider on it.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android::{AndroidRunningInstance, AndroidToolsTargetConnection};
use trail_android_device::{AndroidMockLocationConnection, AndroidMockLocationRestore};
use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_application::{
    ApplicationConnection, ApplicationDetails, ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceRestoreEntry,
    DeviceRestoreLedger, DeviceRestoring, DeviceTransport, InMemoryDeviceRestoreLedger, PhysicalDeviceConnection,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOwnerRequest, SessionReadiness,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};
use trail_tools::ToolSessionContext;

use super::support::FakeAdb;
use crate::{AndroidDevicePlatform, AndroidDeviceToolsProvider, no_device_changes};

pub(super) const PHONE_SERIAL: &str = "192.0.2.7:5555";
pub(super) const PHONE_BOOT: &str = "6c1f0b6e-0c2d-4f3e-9a8b-7d6e5f4a3b2c";

pub(super) fn original_mock_location() -> AndroidMockLocationRestore {
    AndroidMockLocationRestore {
        app_op_mode: "default".to_owned(),
        providers: vec!["gps".to_owned(), "network".to_owned(), "fused".to_owned()],
    }
}

/// The physical phone's connection: its adb target, a clipboard and the mock location.
pub(super) struct FakePhone {
    instance: AndroidRunningInstance,
    ledger: Arc<InMemoryDeviceRestoreLedger>,
    clipboard: Mutex<String>,
    pub events: Mutex<Vec<String>>,
    pub simulated: Mutex<Vec<f64>>,
}

#[async_trait]
impl AndroidToolsTargetConnection for FakePhone {
    async fn android_tools_target(&self) -> TrailResult<AndroidRunningInstance> {
        Ok(self.instance.clone())
    }

    async fn confirm_android_tools_target(&self, expected: &AndroidRunningInstance) -> TrailResult<()> {
        if *expected == self.instance {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::DeviceChanged, "changed").retryable(true))
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for FakePhone {
    async fn read_clipboard(&self) -> TrailResult<String> {
        Ok(self.clipboard.lock().unwrap().clone())
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        let count = text.len();
        *self.clipboard.lock().unwrap() = text;
        Ok(count)
    }
}

#[async_trait]
impl AndroidMockLocationConnection for FakePhone {
    async fn mock_location_original(&self) -> TrailResult<AndroidMockLocationRestore> {
        self.events.lock().unwrap().push("read".to_owned());
        Ok(original_mock_location())
    }

    async fn simulate_location(&self, latitude: f64, _longitude: f64) -> TrailResult<()> {
        let count = self.ledger.entries(&self.instance.device_id).unwrap().len();
        self.events.lock().unwrap().push(format!("simulate(ledger={count})"));
        self.simulated.lock().unwrap().push(latitude);
        Ok(())
    }

    async fn clear_simulated_location(&self) -> TrailResult<bool> {
        self.events.lock().unwrap().push("clear".to_owned());
        Ok(!self.simulated.lock().unwrap().is_empty())
    }
}

fn unused<T>() -> TrailResult<T> {
    Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The phone does not serve it."))
}

#[async_trait]
impl ApplicationConnection for FakePhone {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Ok(vec![InstalledApplication::new("com.example.app", "Example App", false, None, None, None)?])
    }

    async fn application_icon(&self, _: &str) -> TrailResult<ApplicationIcon> {
        unused()
    }

    async fn install_application(&self, _: &Path) -> TrailResult<Option<String>> {
        unused()
    }

    async fn uninstall_application(&self, _: &str) -> TrailResult<()> {
        unused()
    }

    async fn launch_application(&self, _: &str, _: ApplicationLaunchOptions) -> TrailResult<()> {
        unused()
    }

    async fn activate_application(&self, _: &str) -> TrailResult<()> {
        unused()
    }

    async fn terminate_application(&self, _: &str) -> TrailResult<()> {
        unused()
    }

    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        unused()
    }

    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        unused()
    }

    async fn clear_application_data(&self, _: &str) -> TrailResult<()> {
        unused()
    }

    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        unused()
    }

    async fn open_application_url(&self, _: &str) -> TrailResult<()> {
        unused()
    }
}

/// The restore itself is covered by the connection's own tests; the Tool only has to record.
#[async_trait]
impl DeviceRestoring for FakePhone {
    async fn restore(&self, _entry: &DeviceRestoreEntry) -> TrailResult<()> {
        Ok(())
    }
}

impl Capabilities for FakePhone {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn AndroidToolsTargetConnection>(|| self.clone());
        request.offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone());
        request.offer::<dyn AndroidMockLocationConnection>(|| self.clone());
        request.offer::<dyn ApplicationConnection>(|| self.clone());
        request.offer::<dyn DeviceRestoring>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for FakePhone {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

struct PhoneAdapter {
    device: DeviceDescriptor,
    connection: Arc<dyn DeviceSessionConnection>,
}

impl Capabilities for PhoneAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for PhoneAdapter {
    fn adapter_id(&self) -> String {
        "android-device-tools-probe".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for PhoneAdapter {
    fn namespace(&self) -> DeviceNamespace {
        self.device.device_id.namespace()
    }

    async fn resolve_device(&self, _device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(self.connection.clone())
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

/// Opens a Session on `device` over `connection`, recording restores in `ledger`.
pub(super) async fn open_session(
    device: DeviceDescriptor,
    connection: Arc<dyn DeviceSessionConnection>,
    ledger: Arc<InMemoryDeviceRestoreLedger>,
) -> (Arc<RuntimeCoordinator>, SessionHandle) {
    let device_id = device.device_id.clone();
    let mut configuration = RuntimeCoordinatorConfiguration::new(
        "android-device-tools-tests",
        vec![Arc::new(PhoneAdapter { device, connection })],
    );
    configuration.restore_ledger = ledger;
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Test,
        "android-device-tools-tests",
        "tools.device",
        "android-device-tools-tests",
        None,
    )
    .unwrap();
    let handle = runtime.open_session(&device_id, &owner).await.unwrap();
    (runtime, handle)
}

pub(super) fn phone_provider(adb_path: Option<&str>, adb: Arc<FakeAdb>) -> AndroidDeviceToolsProvider {
    AndroidDevicePlatform::with_instances(
        adb_path.map(Into::into),
        &std::env::temp_dir().join("trail-device-tools-tests"),
        adb,
        no_device_changes(),
        Arc::new(|_| Box::pin(async { Err(TrailError::new(TrailErrorCode::DeviceNotFound, "none")) })),
    )
}

pub(super) struct DeviceFixture {
    /// The Session lives as long as the test holds it.
    pub runtime: Arc<RuntimeCoordinator>,
    pub handle: SessionHandle,
    pub provider: AndroidDeviceToolsProvider,
    pub adb: Arc<FakeAdb>,
    pub phone: Arc<FakePhone>,
    pub ledger: Arc<InMemoryDeviceRestoreLedger>,
}

impl DeviceFixture {
    pub(super) async fn open() -> Self {
        Self::open_with(PHONE_BOOT, Some("/test/adb")).await
    }

    /// `target_boot` is what the Session's adb route reports.
    pub(super) async fn open_with(target_boot: &str, adb_path: Option<&str>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::AndroidDevice, "TESTSERIAL01").unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id.clone(),
            "Example Phone",
            "Android 15",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some(PHONE_BOOT.to_owned());
        init.session_readiness = SessionReadiness::Ready;
        init.physical_connection = Some(
            PhysicalDeviceConnection::new(
                [DeviceTransport::Network],
                DeviceTransport::Network,
                "Example Phone 5G",
                None,
                None,
            )
            .unwrap(),
        );
        let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
        let phone = Arc::new(FakePhone {
            instance: AndroidRunningInstance::new(device_id, PHONE_SERIAL, target_boot),
            ledger: ledger.clone(),
            clipboard: Mutex::new("order 1234".to_owned()),
            events: Mutex::default(),
            simulated: Mutex::default(),
        });
        let (runtime, handle) = open_session(DeviceDescriptor::new(init).unwrap(), phone.clone(), ledger.clone()).await;
        let adb = FakeAdb::new();
        let provider = phone_provider(adb_path, adb.clone());
        Self { runtime, handle, provider, adb, phone, ledger }
    }

    pub(super) fn context(&self) -> ToolSessionContext {
        ToolSessionContext::new(self.handle.access())
    }

    pub(super) fn entries(&self) -> Vec<DeviceRestoreEntry> {
        self.ledger.entries(&self.phone.instance.device_id).unwrap()
    }
}
