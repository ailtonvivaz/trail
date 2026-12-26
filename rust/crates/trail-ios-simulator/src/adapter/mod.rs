//! The iOS Simulator provider: which Simulators exist, their power, and a Session per boot.

mod discovery;
mod lifecycle;
mod presentation;
mod profile;
mod sessions;
mod setup_failure;
mod state;

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};

use async_trait::async_trait;
use trail_base::{
    Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventStream, SharedClock,
    TrailError, TrailErrorCode, TrailResult,
};
use trail_device::{
    DeviceDeleteResult, DeviceDescriptor, DeviceDiscoveryProvider, DeviceObservedState, DevicePresentationProvider,
    DeviceStartResult, DeviceStopResult, HostPlatformConfiguration, HostToolchainEvidence, SimulatorProfileConfiguring,
    SimulatorProfileOperating,
};
use trail_ios_frame::IosDeviceFrameResolver;
use trail_ios_guest::{IosSimulatorRegionalEnvironment, IosSimulatorStatusBarClock};
use trail_ios_input::IosAccessibilitySurfaceReading;
use trail_ios_profile::{
    SimulatorFeatureGate, SimulatorPowerStateReading, SimulatorSlimService, SimulatorSlimServiceOptions,
    SlimJournalRecovery,
};
use trail_ios_stream::{IosSimulatorDisplayProbing, IosSimulatorFramebufferDisplayProbe};
use trail_ios_toolchain::{
    IosSimulatorBootIdentityResolver, IosSimulatorBootIdentityResolving, IosSimulatorConfiguration,
    IosSimulatorPowerStateReader, IosSimulatorSystemResources, IosSimulatorToolchainResolver, SharedCommandExecutor,
    SimulatorCommand, SubprocessCommandExecutor, ios_simulator_device_set_changes,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, DeviceShellFrameProvider, GenerationToken, SessionSetupFailure,
    SessionTeardownReport,
};
use trail_screen_recording::ScreenVideoSoundFiles;
use trail_session::{RuntimePolicy, SessionAdapter};

/// Opens a stream of device-set changes; a stop waits on it instead of polling the state.
pub type IosSimulatorStateChanges = Arc<dyn Fn() -> EventStream<()> + Send + Sync>;

/// What an adapter is made of. [`IosSimulatorAdapterParts::new`] fills the production parts; a test
/// replaces what it fakes.
pub struct IosSimulatorAdapterParts {
    pub configuration: IosSimulatorConfiguration,
    pub command_executor: SharedCommandExecutor,
    pub clock: SharedClock,
    pub toolchain_resolver: IosSimulatorToolchainResolver,
    pub system_resources: IosSimulatorSystemResources,
    pub boot_identity_resolver: Arc<dyn IosSimulatorBootIdentityResolving>,
    pub display_probe: Arc<dyn IosSimulatorDisplayProbing>,
    pub state_changes: IosSimulatorStateChanges,
    pub profile_configuration: Arc<dyn SimulatorProfileConfiguring>,
    pub status_bar_clock: IosSimulatorStatusBarClock,
    /// Writes the sound of a screen video; without it a video has none.
    pub sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
}

impl IosSimulatorAdapterParts {
    pub fn new(
        configuration: IosSimulatorConfiguration,
        profile_configuration: Arc<dyn SimulatorProfileConfiguring>,
    ) -> Self {
        Self {
            status_bar_clock: IosSimulatorStatusBarClock::new(&configuration.data_directory),
            command_executor: Arc::new(SubprocessCommandExecutor),
            clock: ContinuousRuntimeClock::shared(),
            toolchain_resolver: IosSimulatorToolchainResolver::default(),
            system_resources: IosSimulatorSystemResources::default(),
            boot_identity_resolver: Arc::new(IosSimulatorBootIdentityResolver::default()),
            display_probe: Arc::new(IosSimulatorFramebufferDisplayProbe::default()),
            state_changes: Arc::new(ios_simulator_device_set_changes),
            sound: None,
            profile_configuration,
            configuration,
        }
    }
}

pub struct IosSimulatorAdapter {
    configuration: IosSimulatorConfiguration,
    command_executor: SharedCommandExecutor,
    clock: SharedClock,
    toolchain_resolver: IosSimulatorToolchainResolver,
    system_resources: IosSimulatorSystemResources,
    boot_identity_resolver: Arc<dyn IosSimulatorBootIdentityResolving>,
    display_probe: Arc<dyn IosSimulatorDisplayProbing>,
    state_changes: IosSimulatorStateChanges,
    state: Arc<state::AdapterState>,
    power_state_reader: IosSimulatorPowerStateReader,
    slim_service: Arc<SimulatorSlimService>,
    /// Puts back, on a new boot, the time zone Trail set before it.
    regional_environment: IosSimulatorRegionalEnvironment,
    /// The custom status bar time, put back and kept moving while a Session is open. Shared with
    /// the tools provider, which sets and clears it.
    status_bar_clock: IosSimulatorStatusBarClock,
    sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
    feature_gate: Arc<SimulatorFeatureGate>,
    shell_frame_resolvers: Mutex<HashMap<String, Arc<IosDeviceFrameResolver>>>,
    device_type_names: Mutex<DeviceTypeNames>,
    /// Reads the accessibility tree for perception and element targeting. Set by the composition
    /// root, because the implementation lives in a crate beside this one. Unset, perception and
    /// element input are unavailable.
    accessibility_surface: RwLock<Option<Arc<dyn IosAccessibilitySurfaceReading>>>,
}

/// The slim boot asks the same in-process reading as the power watch.
struct SlimServicePower(IosSimulatorPowerStateReader);

#[async_trait]
impl SimulatorPowerStateReading for SlimServicePower {
    async fn observed_state(&self, udid: &str) -> Option<DeviceObservedState> {
        self.0.state(udid).await
    }
}

/// Device type identifier to its name (`DeviceDescriptor::model_name`). Read from `simctl` once,
/// and again only when discovery meets a device type that is not here (a new Xcode or runtime); an
/// identifier still unnamed after a read that succeeded is not asked for again.
#[derive(Default)]
struct DeviceTypeNames {
    names: HashMap<String, String>,
    asked: HashSet<String>,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // The maps guarded here only grow by whole entries.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl IosSimulatorAdapter {
    pub const ADAPTER_ID: &str = "ios-simulator";
    const DISPLAY_UNAVAILABLE: &str = "display_unavailable";

    pub fn new(parts: IosSimulatorAdapterParts) -> Arc<Self> {
        let power_state_reader = IosSimulatorPowerStateReader::new(parts.toolchain_resolver.clone());
        let slim_service = SimulatorSlimService::new(
            parts.profile_configuration.clone(),
            &parts.configuration.data_directory,
            parts.command_executor.clone(),
            Arc::new(SlimServicePower(power_state_reader.clone())),
            SimulatorSlimServiceOptions {
                xcrun_path: parts.configuration.xcrun_path.clone(),
                ..SimulatorSlimServiceOptions::default()
            },
        );
        Arc::new(Self {
            regional_environment: IosSimulatorRegionalEnvironment::new(
                &parts.configuration,
                parts.command_executor.clone(),
            ),
            configuration: parts.configuration,
            command_executor: parts.command_executor,
            clock: parts.clock,
            toolchain_resolver: parts.toolchain_resolver,
            system_resources: parts.system_resources,
            boot_identity_resolver: parts.boot_identity_resolver,
            display_probe: parts.display_probe,
            state_changes: parts.state_changes,
            state: Arc::default(),
            power_state_reader,
            slim_service: Arc::new(slim_service),
            status_bar_clock: parts.status_bar_clock,
            sound: parts.sound,
            feature_gate: Arc::new(SimulatorFeatureGate::new(parts.profile_configuration)),
            shell_frame_resolvers: Mutex::default(),
            device_type_names: Mutex::default(),
            accessibility_surface: RwLock::default(),
        })
    }

    pub fn use_accessibility_surface(&self, reader: Arc<dyn IosAccessibilitySurfaceReading>) {
        *self.accessibility_surface.write().unwrap_or_else(PoisonError::into_inner) = Some(reader);
    }

    fn accessibility_surface(&self) -> Option<Arc<dyn IosAccessibilitySurfaceReading>> {
        self.accessibility_surface.read().unwrap_or_else(PoisonError::into_inner).clone()
    }

    pub fn status_bar_clock(&self) -> IosSimulatorStatusBarClock {
        self.status_bar_clock.clone()
    }

    /// Waits for a slim boot's undo to finish. For an orderly shutdown and for live tests.
    pub async fn await_slim_undo(&self, device_id: &DeviceId) {
        self.slim_service.await_undo(device_id.native_identifier()).await;
    }

    /// Undoes every slim boot a previous daemon did not finish. Runs at daemon start, before
    /// anything touches a device, so no Simulator is ever left slim outside Trail.
    pub async fn recover_pending_slim_boots(&self) -> Vec<SlimJournalRecovery> {
        self.slim_service.recover_pending_slim_boots().await
    }

    fn simctl<'a>(&self, arguments: impl IntoIterator<Item = &'a str>) -> SimulatorCommand {
        SimulatorCommand::new(&self.configuration.xcrun_path, std::iter::once("simctl").chain(arguments))
    }
}

/// A retryable failure that names the device.
fn device_error(code: TrailErrorCode, message: &str, device_id: &DeviceId) -> TrailError {
    TrailError::new(code, message).retryable(true).detail("deviceId", device_id.as_str())
}

impl Capabilities for IosSimulatorAdapter {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DevicePresentationProvider>(|| self.clone())
            .offer::<dyn DeviceShellFrameProvider>(|| self.clone())
            .offer::<dyn SimulatorProfileOperating>(|| self.clone());
    }
}

#[async_trait]
impl DeviceDiscoveryProvider for IosSimulatorAdapter {
    fn adapter_id(&self) -> String {
        Self::ADAPTER_ID.to_owned()
    }

    async fn host_platform_configuration(&self) -> HostPlatformConfiguration {
        discovery::host_platform_configuration(&self.toolchain_resolver)
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.discover().await
    }
}

#[async_trait]
impl SessionAdapter for IosSimulatorAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn host_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        self.toolchain_evidence()
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.resolve(device_id).await
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.start(device_id).await
    }

    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        self.stop(device_id).await
    }

    async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        self.delete(device_id).await
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.create(device, token, policy).await
    }

    /// In process through CoreSimulator, so the power watch sees a stop as it starts.
    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        self.power_state_reader.state(device_id.native_identifier()).await
    }

    /// The Session's resources live in this daemon (HID, stream, helper connections) and nothing
    /// runs inside the guest on its behalf, so a dropped generation leaves nothing to terminate:
    /// absence is proven by clearing the reservation.
    async fn recover_session_absence(&self, device_id: &DeviceId) -> SessionTeardownReport {
        self.state.clear(device_id);
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        self.shut_down().await
    }
}
