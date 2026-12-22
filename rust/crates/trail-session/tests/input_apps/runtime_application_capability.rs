use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_application::{
    ApplicationConnection, ApplicationDetails, ApplicationIcon, ApplicationIconUnavailableReason,
    ApplicationLaunchOptions, ApplicationOperation, InstalledApplication,
};
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::support::{owner, runtime_with, started_device};

struct InstallApplicationAdapter {
    device: DeviceDescriptor,
    connection: Arc<InstallRecordingApplicationConnection>,
}

impl Capabilities for InstallApplicationAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for InstallApplicationAdapter {
    fn adapter_id(&self) -> String {
        "install-application-test".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for InstallApplicationAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected test device."));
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
                error: TrailError::new(TrailErrorCode::DeviceChanged, "Unexpected test generation."),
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

#[derive(Default)]
struct InstallRecordingApplicationConnection {
    installed: Mutex<Vec<PathBuf>>,
}

impl InstallRecordingApplicationConnection {
    fn installed(&self) -> Vec<PathBuf> {
        self.installed.lock().unwrap().clone()
    }
}

fn unexpected_operation(value: &str) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, format!("Unexpected Application test operation: {value}"))
}

fn not_used() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Not used by this test.")
}

impl Capabilities for InstallRecordingApplicationConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn ApplicationConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for InstallRecordingApplicationConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl ApplicationConnection for InstallRecordingApplicationConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Ok(Vec::new())
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::ProviderUnavailable)
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        self.installed.lock().unwrap().push(bundle.to_path_buf());
        Ok(None)
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        Err(unexpected_operation(application_id))
    }

    async fn launch_application(&self, application_id: &str, _options: ApplicationLaunchOptions) -> TrailResult<()> {
        Err(unexpected_operation(application_id))
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        Err(unexpected_operation(application_id))
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        Err(unexpected_operation(application_id))
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        Err(unexpected_operation(application_id))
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
        Err(unexpected_operation(url))
    }
}

#[tokio::test]
async fn install_accepts_a_local_platform_artifact() {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "install-boundary").unwrap();
    let device = started_device(&device_id, "boot-install-boundary");
    let connection = Arc::new(InstallRecordingApplicationConnection::default());
    let adapter = Arc::new(InstallApplicationAdapter { device, connection: connection.clone() });
    let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
    let owner = owner(SessionClientKind::Test, "runtime-application-test", "application.install", "install-boundary");
    runtime
        .with_session(&device_id, &owner, SessionOperationKind::Change, |access| {
            let connection = connection.clone();
            async move {
                let apk = Path::new("/tmp/trail-runtime-install-boundary.apk");
                let receipt = access.install_application(apk).await?;

                assert_eq!(receipt.operation, ApplicationOperation::Install);
                assert_eq!(connection.installed(), [apk.to_path_buf()]);
                Ok(())
            }
        })
        .await
        .unwrap();

    assert!(runtime.shutdown().await.cleanup_failures.is_empty());
}
