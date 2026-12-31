//! The Android Emulator's implementation of the shared tool contracts.
//!
//! The adb and Runner tools are [`AndroidToolsBacking`]'s (shared with physical devices); what only
//! the Emulator has is offered here, so the daemon sees one stable, deterministic capability
//! catalog. A capability Trail does not serve is neither offered nor listed.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};

use async_trait::async_trait;
use trail_android::command::SharedCommandRunner;
use trail_android::emulator::{EmulatorInstanceResolver, SilentEmulators};
use trail_android::tooling::{HostToolResolution, HostToolResolutionError};
use trail_android::{AndroidDeviceListChanges, AndroidRunningInstance};
use trail_android_emulator::{AndroidEmulatorAdapter, AndroidEmulatorConfiguration};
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

type InstanceResolver = EmulatorInstanceResolver<SharedCommandRunner>;

enum ResolverSource {
    Adapter(Arc<AndroidEmulatorAdapter>),
    Fixed(Result<InstanceResolver, SafeDiagnostic>),
}

impl ResolverSource {
    fn get(&self) -> Result<&InstanceResolver, SafeDiagnostic> {
        match self {
            Self::Adapter(adapter) => adapter.tool_resolver(),
            Self::Fixed(resolver) => resolver.as_ref().map_err(Clone::clone),
        }
    }
}

/// What is the Emulator's own about its tools.
pub struct AndroidEmulatorPlatform {
    pub configuration: AndroidEmulatorConfiguration,
    instance_resolver: ResolverSource,
    pub camera_registry: AndroidCameraRegistry,
    pub(crate) fingerprint_pacer: AndroidFingerprintPacer,
    network: OnceLock<AndroidNetworkCoordinator>,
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
    /// Use the adapter's SDK even when setup installs it after the provider is built.
    pub fn provider(adapter: Arc<AndroidEmulatorAdapter>) -> AndroidEmulatorToolsProvider {
        Self::build(
            adapter.configuration().clone(),
            adapter.command_runner(),
            Arc::new(AndroidCameraDiscoveryLocator::process()),
            ResolverSource::Adapter(adapter),
        )
    }

    /// The provider over tools already resolved.
    pub fn with_resolution(
        configuration: AndroidEmulatorConfiguration,
        resolution: Result<HostToolResolution, HostToolResolutionError>,
        command_runner: SharedCommandRunner,
        emulator_locator: Arc<dyn AndroidCameraEmulatorLocating>,
    ) -> AndroidEmulatorToolsProvider {
        let resolver = resolution
            .map(|tools| {
                EmulatorInstanceResolver::new(tools.adb.executable_path, command_runner.clone())
                    .with_silent(SilentEmulators::process())
            })
            .map_err(|error| {
                SafeDiagnostic::new(
                    error.code(),
                    error.message,
                    vec![
                        DiagnosticField::new("tool", error.tool.name()),
                        DiagnosticField::new("searchAttemptCount", error.search_attempts.len().to_string()),
                    ],
                )
            });
        Self::build(configuration, command_runner, emulator_locator, ResolverSource::Fixed(resolver))
    }

    fn build(
        configuration: AndroidEmulatorConfiguration,
        command_runner: SharedCommandRunner,
        emulator_locator: Arc<dyn AndroidCameraEmulatorLocating>,
        instance_resolver: ResolverSource,
    ) -> AndroidEmulatorToolsProvider {
        let screen_reader_restore_store =
            Arc::new(AndroidScreenReaderRestoreStore::in_data_directory(&configuration.data_directory));
        let camera_registry = AndroidCameraRegistry::new(&configuration, emulator_locator.clone());
        let platform = Self {
            camera_registry,
            fingerprint_pacer: AndroidFingerprintPacer::default(),
            configuration,
            instance_resolver,
            network: OnceLock::new(),
            emulator_locator,
            located_boots: Mutex::default(),
        };
        let mut provider = AndroidToolsBacking::new(platform, command_runner);
        provider.screen_reader_restore_store = screen_reader_restore_store;
        provider
    }

    /// All Sessions and provider clones share the proxy ownership and per-device locks.
    pub(crate) fn network(&self) -> Option<&AndroidNetworkCoordinator> {
        let resolver = self.instance_resolver.get().ok()?;
        Some(self.network.get_or_init(|| {
            AndroidNetworkCoordinator::new(
                resolver.adb_path(),
                resolver.runner().clone(),
                AndroidToolsPolicy::default().command_timeout,
            )
        }))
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

    fn adb(&self) -> Result<&Path, SafeDiagnostic> {
        self.instance_resolver.get().map(InstanceResolver::adb_path)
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
        let Ok(resolver) = self.instance_resolver.get() else {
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
        let Ok(resolver) = self.instance_resolver.get() else {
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
