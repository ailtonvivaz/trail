//! The adb and Runner tools are the ones the Emulator serves ([`AndroidToolsBacking`]); only the way
//! to the device differs. An operation addresses the exact adb route and boot the Session generation
//! rides on, never a serial resolved on the side, so a device that rebooted or changed route under
//! the Session fails as `device_changed`. What only the Emulator has (camera, biometrics, location by
//! console) is not offered here.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use trail_android::command::SharedCommandRunner;
use trail_android::{AndroidDeviceListChanges, AndroidRunningInstance, AndroidToolsTargetConnection};
use trail_android_device::AndroidDeviceAdapter;
use trail_base::{CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_location::LocationToolProvider;
use trail_tools::{NetworkToolProvider, ToolCapabilityAvailability, ToolSessionContext};

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};
use crate::screen_reader::AndroidScreenReaderRestoreStore;

const PROVIDER_ID: &str = "android-device-tools";

/// Where a crash watch, which holds no lease, finds the device's adb route.
pub type AndroidCrashInstances =
    Arc<dyn Fn(DeviceId) -> BoxFuture<'static, TrailResult<AndroidRunningInstance>> + Send + Sync>;

pub struct AndroidDevicePlatform {
    adb: Result<PathBuf, SafeDiagnostic>,
    crash_instances: AndroidCrashInstances,
}

pub type AndroidDeviceToolsProvider = AndroidToolsBacking<AndroidDevicePlatform>;

impl AndroidDevicePlatform {
    /// The tools of the devices `adapter` drives.
    pub fn provider(
        adapter: &Arc<AndroidDeviceAdapter>,
        data_directory: &Path,
        command_runner: SharedCommandRunner,
        device_changes: AndroidDeviceListChanges,
    ) -> AndroidDeviceToolsProvider {
        let instances = adapter.clone();
        Self::with_instances(
            adapter.resolved_adb_path().map(Path::to_path_buf),
            data_directory,
            command_runner,
            device_changes,
            Arc::new(move |device_id| {
                let adapter = instances.clone();
                Box::pin(async move { adapter.resolve_active_instance(&device_id, None).await })
            }),
        )
    }

    pub fn with_instances(
        adb_executable_path: Option<PathBuf>,
        data_directory: &Path,
        command_runner: SharedCommandRunner,
        device_changes: AndroidDeviceListChanges,
        crash_instances: AndroidCrashInstances,
    ) -> AndroidDeviceToolsProvider {
        let adb = adb_executable_path.ok_or_else(|| {
            SafeDiagnostic::new(
                "android_adb_unavailable",
                "ADB is unavailable for physical Android Tools.",
                vec![DiagnosticField::new("providerId", PROVIDER_ID)],
            )
        });
        let platform = Self { adb, crash_instances };
        let mut tools = AndroidToolsBacking::new(platform, command_runner);
        tools.device_changes = device_changes;
        tools.screen_reader_restore_store =
            Arc::new(AndroidScreenReaderRestoreStore::in_data_directory(data_directory));
        tools
    }
}

#[async_trait]
impl AndroidToolsPlatform for AndroidDevicePlatform {
    fn provider_id(&self) -> &'static str {
        PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidDevice
    }

    fn adb(&self) -> Result<&Path, SafeDiagnostic> {
        self.adb.as_deref().map_err(Clone::clone)
    }

    /// A physical phone is the person's own: clipboard and accessibility changes ask first and are
    /// undone by the restore ledger.
    fn guards_device_changes(&self) -> bool {
        true
    }

    fn watches_crashes_through_session(&self) -> bool {
        true
    }

    fn validate(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let actual = context.device_id().namespace();
        if actual == self.namespace() {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The physical Android Tools provider cannot serve this device namespace.",
        )
        .detail("providerId", PROVIDER_ID)
        .detail("expectedNamespace", self.namespace().as_str())
        .detail("actualNamespace", actual.as_str())
        .detail("deviceId", context.device_id().as_str())
        .detail("sessionId", context.session_id()))
    }

    async fn require_instance(&self, context: &ToolSessionContext) -> TrailResult<AndroidRunningInstance> {
        if self.adb.is_err() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android host tooling is unavailable for this Tool operation.",
            )
            .detail("providerId", PROVIDER_ID)
            .detail("deviceId", context.device_id().as_str())
            .cause(TrailErrorCode::HostTransportUnavailable));
        }
        let instance = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidToolsTargetConnection>| async move {
                connection.android_tools_target().await
            })
            .await?;
        let expected = context.access.boot_identity().to_lowercase();
        let actual = instance.boot_identity.to_lowercase();
        if expected.is_empty() || actual == expected {
            return Ok(instance);
        }
        let error =
            TrailError::new(TrailErrorCode::DeviceChanged, "The physical Android device rebooted under the Session.")
                .retryable(true)
                .detail("deviceId", context.device_id().as_str())
                .detail("expectedBootIdentity", expected)
                .detail("actualBootIdentity", actual);
        context.access.invalidate_session(error.clone());
        Err(error)
    }

    async fn confirm_instance(
        &self,
        expected: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let confirmed = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidToolsTargetConnection>| async move {
                connection.confirm_android_tools_target(expected).await
            })
            .await;
        if let Err(error) = &confirmed
            && error.code == TrailErrorCode::DeviceChanged
        {
            context.access.invalidate_session(error.clone());
        }
        confirmed
    }

    async fn crash_watch_instance(&self, device_id: &DeviceId) -> TrailResult<AndroidRunningInstance> {
        (self.crash_instances)(device_id.clone()).await
    }

    async fn capabilities(
        &self,
        tools: &AndroidDeviceToolsProvider,
        context: &ToolSessionContext,
    ) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        let runner = tools.runner_tools_readiness(context).await?;
        let mut catalog = tools.observability_capabilities();
        catalog.push(tools.screen_reader_capability(runner.talkback_installed));
        catalog.push(tools.accessibility_capability(runner.accessibility));
        catalog.push(tools.clipboard_capability(runner.clipboard, runner.clipboard_write));
        catalog.push(tools.permissions_capability());
        catalog.push(tools.app_data_capability());
        catalog.push(tools.regional_capability(runner.regional));
        catalog.push(tools.network_unsupported_capability());
        catalog.push(tools.mock_location_capability());
        Ok(catalog)
    }

    fn offer(tools: &Arc<AndroidDeviceToolsProvider>, request: &mut CapabilityRequest) {
        request.offer::<dyn LocationToolProvider>(|| tools.clone());
        request.offer::<dyn NetworkToolProvider>(|| tools.clone());
    }
}
