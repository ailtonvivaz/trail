//! The Android Emulator's implementation of the shared tool contracts.
//!
//! The adb and Runner tools are [`AndroidToolsBacking`]'s (shared with physical devices); what only
//! the Emulator has is offered here, so the daemon sees one stable, deterministic capability
//! catalog. A capability Trail does not serve is neither offered nor listed.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android::command::{SharedCommandRunner, SubprocessRunner};
use trail_android::emulator::{EmulatorInstanceResolver, SilentEmulators};
use trail_android::tooling::{
    HostEnvironment, HostToolOverrides, HostToolResolution, HostToolResolutionError, HostToolResolver,
    LocalHostToolFileSystem,
};
use trail_android::{AndroidDeviceListChanges, AndroidRunningInstance};
use trail_android_emulator::AndroidEmulatorConfiguration;
use trail_base::{
    Buffering, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_location::LocationToolProvider;
use trail_tools::{
    BiometricsToolProvider, CameraToolProvider, NetworkToolProvider, ToolCapabilityAvailability, ToolSessionContext,
};

use super::{AndroidCameraDiscoveryLocator, AndroidCameraEmulatorLocating};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform, AndroidToolsPolicy};
use crate::biometrics::AndroidFingerprintPacer;
use crate::camera::AndroidCameraRegistry;
use crate::network::AndroidNetworkCoordinator;
use crate::screen_reader::AndroidScreenReaderRestoreStore;

const PROVIDER_ID: &str = "android-emulator-tools";

/// What is the Emulator's own about its tools.
pub struct AndroidEmulatorPlatform {
    pub configuration: AndroidEmulatorConfiguration,
    pub(crate) tools: Option<HostToolResolution>,
    instance_resolver: Option<EmulatorInstanceResolver<SharedCommandRunner>>,
    pub camera_registry: AndroidCameraRegistry,
    pub(crate) fingerprint_pacer: AndroidFingerprintPacer,
    pub(crate) network: Option<Arc<AndroidNetworkCoordinator>>,
    /// How Trail reaches each running Emulator's own control endpoint (gRPC).
    pub emulator_locator: Arc<dyn AndroidCameraEmulatorLocating>,
    /// The boot in which each Emulator's guest already took a location Trail set.
    pub(crate) located_boots: Mutex<HashMap<DeviceId, String>>,
}

pub type AndroidEmulatorToolsProvider = AndroidToolsBacking<AndroidEmulatorPlatform>;

/// No host signal: a stream that ends at once.
pub fn no_device_changes() -> AndroidDeviceListChanges {
    Arc::new(|| event_stream(Buffering::Unbounded).1)
}

impl AndroidEmulatorPlatform {
    /// The provider of this computer's Android SDK. A SDK that cannot be resolved still makes a
    /// provider, which says why in its catalog.
    pub fn provider(
        configuration: AndroidEmulatorConfiguration,
        overrides: &HostToolOverrides,
        environment: &HostEnvironment,
    ) -> AndroidEmulatorToolsProvider {
        let resolution = HostToolResolver::new(LocalHostToolFileSystem).resolve(overrides, environment);
        Self::with_resolution(
            configuration,
            resolution,
            Arc::new(SubprocessRunner),
            Arc::new(AndroidCameraDiscoveryLocator::process()),
        )
    }

    /// The provider over tools already resolved.
    pub fn with_resolution(
        configuration: AndroidEmulatorConfiguration,
        resolution: Result<HostToolResolution, HostToolResolutionError>,
        command_runner: SharedCommandRunner,
        emulator_locator: Arc<dyn AndroidCameraEmulatorLocating>,
    ) -> AndroidEmulatorToolsProvider {
        let (tools, diagnostic) = match resolution {
            Ok(tools) => (Some(tools), None),
            Err(error) => {
                let diagnostic = SafeDiagnostic::new(
                    error.code(),
                    error.message.clone(),
                    vec![
                        DiagnosticField::new("tool", error.tool.name()),
                        DiagnosticField::new("searchAttemptCount", error.search_attempts.len().to_string()),
                    ],
                );
                (None, Some(diagnostic))
            }
        };
        let adb = tools.as_ref().map(|tools| tools.adb.executable_path.clone());
        let screen_reader_restore_store =
            Arc::new(AndroidScreenReaderRestoreStore::in_data_directory(&configuration.data_directory));
        let camera_registry = AndroidCameraRegistry::new(&configuration, emulator_locator.clone());
        let platform = Self {
            camera_registry,
            fingerprint_pacer: AndroidFingerprintPacer::default(),
            configuration,
            instance_resolver: adb.as_ref().map(|adb| {
                EmulatorInstanceResolver::new(adb, command_runner.clone()).with_silent(SilentEmulators::process())
            }),
            network: adb.as_ref().map(|adb| {
                let timeout = AndroidToolsPolicy::default().command_timeout;
                Arc::new(AndroidNetworkCoordinator::new(adb, command_runner.clone(), timeout))
            }),
            tools,
            emulator_locator,
            located_boots: Mutex::default(),
        };
        let mut provider = AndroidToolsBacking::new(platform, adb, diagnostic, command_runner);
        provider.screen_reader_restore_store = screen_reader_restore_store;
        provider
    }
}

#[async_trait]
impl AndroidToolsPlatform for AndroidEmulatorPlatform {
    fn provider_id(&self) -> &'static str {
        PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    fn validate(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let actual = context.device_id().namespace();
        if actual == self.namespace() {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android Emulator Tools provider cannot serve this device namespace.",
        )
        .detail("providerId", PROVIDER_ID)
        .detail("expectedNamespace", self.namespace().as_str())
        .detail("actualNamespace", actual.as_str())
        .detail("deviceId", context.device_id().as_str())
        .detail("sessionId", context.session_id()))
    }

    async fn require_instance(&self, context: &ToolSessionContext) -> TrailResult<AndroidRunningInstance> {
        let Some(resolver) = &self.instance_resolver else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android host tooling is unavailable for this Tool operation.",
            )
            .detail("providerId", PROVIDER_ID)
            .detail("deviceId", context.device_id().as_str())
            .cause(TrailErrorCode::HostTransportUnavailable));
        };
        let boot_identity = context.access.boot_identity();
        let resolved = resolver.resolve(context.device_id(), Some(&boot_identity)).await;
        if let Err(error) = &resolved
            && error.code == TrailErrorCode::DeviceChanged
        {
            context.access.invalidate_session(error.clone());
        }
        resolved
    }

    async fn confirm_instance(
        &self,
        expected: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let current = self.require_instance(context).await?;
        if current == *expected {
            return Ok(());
        }
        let error = TrailError::new(
            TrailErrorCode::DeviceChanged,
            "The Android Emulator instance changed during the Tool operation.",
        )
        .retryable(true)
        .detail("deviceId", context.device_id().as_str())
        .detail("expectedSerial", &expected.serial)
        .detail("actualSerial", &current.serial);
        context.access.invalidate_session(error.clone());
        Err(error)
    }

    async fn crash_watch_instance(&self, device_id: &DeviceId) -> TrailResult<AndroidRunningInstance> {
        let Some(resolver) = &self.instance_resolver else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android crash watcher cannot serve this device.",
            )
            .detail("deviceId", device_id.as_str())
            .cause(TrailErrorCode::HostTransportUnavailable));
        };
        resolver.resolve(device_id, None).await
    }

    async fn capabilities(
        &self,
        tools: &AndroidEmulatorToolsProvider,
        context: &ToolSessionContext,
    ) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        let runner = tools.runner_tools_readiness(context).await?;
        // Every capability's entry goes here, in the catalog's order.
        let mut catalog = tools.observability_capabilities();
        catalog.push(tools.screen_reader_capability(runner.talkback_installed));
        catalog.push(tools.accessibility_capability(runner.accessibility));
        catalog.push(tools.clipboard_capability(runner.clipboard, runner.clipboard_write));
        catalog.push(tools.location_capability());
        catalog.push(tools.permissions_capability());
        catalog.push(tools.app_data_capability());
        catalog.push(tools.network_capability());
        catalog.push(tools.biometrics_capability());
        catalog.push(tools.camera_capability());
        catalog.push(tools.regional_capability(runner.regional));
        Ok(catalog)
    }

    /// The Emulator's own tools are offered here.
    fn offer(tools: &Arc<AndroidEmulatorToolsProvider>, request: &mut CapabilityRequest) {
        request.offer::<dyn LocationToolProvider>(|| tools.clone());
        request.offer::<dyn NetworkToolProvider>(|| tools.clone());
        request.offer::<dyn BiometricsToolProvider>(|| tools.clone());
        request.offer::<dyn CameraToolProvider>(|| tools.clone());
    }
}
