//! The iOS Simulator's Tool provider: one configured substrate that every domain shares.
//!
//! Discovery does not launch a native subprocess. It reports the stable product catalog and checks
//! only local hook-binary availability.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{SimulatorProfileConfiguring, StaticSimulatorProfileConfiguration};
use trail_ios_accessibility::{IosAccessibilityAppAccessRestoring, IosSimulatorAccessibilityTools};
use trail_ios_diagnostics::{IosSimulatorDiagnosticsProvider, IosSimulatorToolsPolicy};
use trail_ios_guest::IosSimulatorStatusBarClock;
use trail_ios_hooks::{
    IosSimulatorCameraTool, IosSimulatorHooksCoordinator, IosSimulatorNetworkTool, IosSimulatorReactNativeTool,
};
use trail_ios_profile::SimulatorFeatureGate;
use trail_ios_toolchain::{
    IosSimulatorConfiguration, IosSimulatorGuestServices, SharedCommandExecutor, SimulatorCommand,
};
use trail_tools::ToolSessionContext;

use crate::biometrics::{IosSimulatorBiometricSensorReading, IosSimulatorHostBiometricSensor};
use crate::permissions::{IosSimulatorNotificationSettingsController, IosSimulatorNotificationSettingsControlling};
use crate::screen_reader::IosScreenReaderConnection;

pub const PROVIDER_ID: &str = "ios-simulator-tools";

/// Every field is one substrate the domains share; a composition replaces the ones it configures.
#[derive(Clone)]
pub struct IosSimulatorToolsProvider {
    pub configuration: IosSimulatorConfiguration,
    pub command_executor: SharedCommandExecutor,
    pub policy: IosSimulatorToolsPolicy,
    pub accessibility: IosSimulatorAccessibilityTools,
    /// Logs, performance and app data; also the composition's source of crash evidence.
    pub diagnostics: IosSimulatorDiagnosticsProvider,
    /// The hooks that network capture and the camera share. Replace it with
    /// [`Self::with_hooks`], which rebuilds both.
    pub hooks: IosSimulatorHooksCoordinator,
    pub network: IosSimulatorNetworkTool,
    pub camera: IosSimulatorCameraTool,
    pub react_native: IosSimulatorReactNativeTool,
    pub notification_settings: Arc<dyn IosSimulatorNotificationSettingsControlling>,
    pub biometric_sensor: Arc<dyn IosSimulatorBiometricSensorReading>,
    pub guest_services: IosSimulatorGuestServices,
    /// Refuses an action whose guest feature this Simulator has turned off, and offers to turn it
    /// on, instead of letting it succeed and change nothing.
    pub feature_gate: SimulatorFeatureGate,
    /// The custom status bar time; the same instance as the adapter's, which puts it back and
    /// keeps it moving while a Session is open.
    pub status_bar_clock: IosSimulatorStatusBarClock,
}

impl IosSimulatorToolsProvider {
    /// With no profile store: nothing is gated beyond the stock profile.
    pub fn new(configuration: IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        let profile: Arc<dyn SimulatorProfileConfiguring> = Arc::new(StaticSimulatorProfileConfiguration::default());
        let policy = IosSimulatorToolsPolicy::default();
        let hooks = IosSimulatorHooksCoordinator::new(configuration.clone(), command_executor.clone())
            .timeout(policy.hooks_command_timeout);
        Self {
            diagnostics: IosSimulatorDiagnosticsProvider::new(
                configuration.clone(),
                command_executor.clone(),
                Arc::new(ContinuousRuntimeClock),
            ),
            network: IosSimulatorNetworkTool::new(hooks.clone()),
            camera: IosSimulatorCameraTool::new(configuration.clone(), hooks.clone()),
            react_native: IosSimulatorReactNativeTool::new(configuration.clone(), command_executor.clone())
                .container_timeout(policy.app_data_container_timeout),
            hooks,
            accessibility: IosSimulatorAccessibilityTools::new(
                PROVIDER_ID,
                configuration.clone(),
                command_executor.clone(),
                Arc::new(VoiceOverAppAccess),
            ),
            notification_settings: Arc::new(IosSimulatorNotificationSettingsController::new(
                &configuration,
                command_executor.clone(),
            )),
            biometric_sensor: Arc::new(IosSimulatorHostBiometricSensor),
            guest_services: IosSimulatorGuestServices::default(),
            feature_gate: SimulatorFeatureGate::new(profile),
            status_bar_clock: IosSimulatorStatusBarClock::new(&configuration.data_directory),
            policy,
            configuration,
            command_executor,
        }
    }

    /// The bounds of the host operations, for this provider and its diagnostics. The hooks keep
    /// the timeout of their own coordinator.
    #[must_use]
    pub fn with_policy(mut self, policy: IosSimulatorToolsPolicy) -> Self {
        self.diagnostics = self.diagnostics.with_policy(policy);
        self.policy = policy;
        self
    }

    #[must_use]
    pub fn with_hooks(mut self, hooks: IosSimulatorHooksCoordinator) -> Self {
        self.network = IosSimulatorNetworkTool::new(hooks.clone());
        self.camera = IosSimulatorCameraTool::new(self.configuration.clone(), hooks.clone());
        self.hooks = hooks;
        self
    }

    pub(crate) fn namespace_of_devices(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    pub(crate) fn require_device(&self, device_id: &DeviceId, message: &str) -> TrailResult<()> {
        if device_id.namespace() == self.namespace_of_devices() {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message))
    }

    pub(crate) fn require_context(&self, context: &ToolSessionContext, message: &str) -> TrailResult<()> {
        self.require_device(context.device_id(), message)
    }

    pub(crate) fn xcrun<I, S>(&self, arguments: I) -> SimulatorCommand
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        SimulatorCommand::new(self.configuration.xcrun_path.clone(), arguments).output_limit_bytes(64 * 1_024)
    }

    pub(crate) fn mutation_timeout(&self) -> Duration {
        self.policy.environment_mutation_timeout
    }
}

/// Application accessibility is turned back on by the Session's VoiceOver helper.
struct VoiceOverAppAccess;

#[async_trait]
impl IosAccessibilityAppAccessRestoring for VoiceOverAppAccess {
    async fn restore_app_access(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        context
            .access
            .with_platform_connection(|connection: Arc<dyn IosScreenReaderConnection>| async move {
                connection.voice_over_controller().await?.restore_app_access().await
            })
            .await
    }
}
