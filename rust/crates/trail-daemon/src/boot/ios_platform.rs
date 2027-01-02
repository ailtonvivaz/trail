//! The iOS Simulators in this process: their adapter, their tools and what the Mac lends them.

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use trail_android_tools::emulator_sound_output;
use trail_base::{DeviceNamespace, EventStream, SharedClock, TrailResult};
use trail_daemon_application::{
    DaemonApplicationConfiguration, DaemonMicrophoneDriverControlling, DaemonSoundOutputs, HostCameraDeviceChanges,
    SoundOutputProviders,
};
use trail_daemon_services::{CaptureMediaCodec, DaemonSimulatorProfileStore};
use trail_device::{
    PlatformSetupProvider, SimulatorProfileConfiguring, SystemAudioRecordingEnvironment, SystemAudioRecordingIntent,
};
use trail_host::paths::TrailPaths;
use trail_ios_accessibility::IosAccessibilitySurfaceAdapter;
use trail_ios_hooks::{
    CameraHostCatalog, IosHooksLibraryBuilder, IosSimulatorHooksCoordinator, SystemHostCameraInventory,
};
use trail_ios_microphone::{
    HostSoundPlayer, IosSimulatorMicrophoneProvider, IosSimulatorSoundOutputProvider, MacHostMicrophone,
    MacHostSoundOutputs, MicrophoneAudio, MicrophoneDriverAdapter, TrailMicrophoneDriver,
};
use trail_ios_profile::{SimulatorFeatureGate, SimulatorSlimEnvironment};
use trail_ios_setup::IosPlatformSetupProvider;
use trail_ios_simulator::{IosSimulatorAdapter, IosSimulatorAdapterParts};
use trail_ios_simulator_tools::IosSimulatorToolsProvider;
use trail_ios_stream::SystemAudioTapProbe;
use trail_ios_toolchain::{
    CoreSimulatorGuestPrograms, IosSimulatorConfiguration, IosSimulatorToolchainResolver, SharedCommandExecutor,
    SimulatorGuestProgramExecutor, SubprocessCommandExecutor,
};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    HostCameraInventory, HostMicrophone, MicrophoneProvider, MicrophoneRenderer, MicrophoneSelection,
    SoundOutputProvider, SoundPlaying,
};

use super::TrailDaemonConfiguration;
use super::daemon_composition::recording_sounds;

static LOG: Logger = Logger::new(Area::Daemon, "ios-simulators");

pub(super) struct IosPlatform {
    pub(super) adapter: Arc<IosSimulatorAdapter>,
    pub(super) tools: Arc<IosSimulatorToolsProvider>,
    pub(super) host_microphone: Arc<dyn HostMicrophone>,
    profile_store: Arc<DaemonSimulatorProfileStore>,
    microphone_driver: Arc<dyn DaemonMicrophoneDriverControlling>,
    setup: Arc<dyn PlatformSetupProvider>,
}

impl IosPlatform {
    pub(super) fn new(configuration: &TrailDaemonConfiguration) -> Self {
        let data_directory = &configuration.data_directory;
        let cache = TrailPaths::new(data_directory).cache();
        let simulators = IosSimulatorConfiguration::new(data_directory);
        let guest_programs = CoreSimulatorGuestPrograms::new(IosSimulatorToolchainResolver::default());
        let executor: SharedCommandExecutor =
            Arc::new(SimulatorGuestProgramExecutor::new(Arc::new(guest_programs), Arc::new(SubprocessCommandExecutor)));
        // One owner for the Simulator profile; the environment only seeds a Trail that has never
        // been told anything.
        let profile_store = Arc::new(DaemonSimulatorProfileStore::with(
            data_directory,
            SimulatorSlimEnvironment::seed_config_from_process(),
            Arc::new(std::time::SystemTime::now),
        ));
        let profile: Arc<dyn SimulatorProfileConfiguring> = profile_store.clone();
        let mut parts = IosSimulatorAdapterParts::new(simulators.clone(), profile.clone());
        parts.command_executor = executor.clone();
        parts.sound = Some(recording_sounds());
        let adapter = IosSimulatorAdapter::new(parts);
        // Perception and element targeting read the host accessibility tree.
        adapter.use_accessibility_surface(Arc::new(IosAccessibilitySurfaceAdapter::default()));

        let hooks_library = IosHooksLibraryBuilder::new(
            configuration.ios_source_directory.join("TrailHooks"),
            cache.join("ios-hooks"),
            executor.clone(),
        );
        warm_up(&hooks_library);
        let hooks =
            IosSimulatorHooksCoordinator::new(simulators.clone(), executor.clone()).library_builder(hooks_library);
        let mut tools = IosSimulatorToolsProvider::new(simulators, executor.clone()).with_hooks(hooks);
        tools.feature_gate = SimulatorFeatureGate::new(profile);
        tools.status_bar_clock = adapter.status_bar_clock();

        let driver = TrailMicrophoneDriver::new(
            configuration.ios_source_directory.join("TrailMicrophone"),
            configuration.microphone_driver_bundle.clone(),
            cache.join("microphone-driver"),
            executor,
        );
        // Trail Microphone is the simulators' input: playing it would send the device back to
        // itself.
        let excluded = [TrailMicrophoneDriver::DEVICE_UID, TrailMicrophoneDriver::FEED_UID].map(str::to_owned);
        Self {
            adapter,
            tools: Arc::new(tools),
            host_microphone: Arc::new(MacHostMicrophone::new(excluded)),
            profile_store,
            microphone_driver: Arc::new(MicrophoneDriverAdapter::new(Arc::new(driver))),
            // The same Xcode discovery the adapter uses (`DEVELOPER_DIR`, then `xcode-select`).
            setup: Arc::new(IosPlatformSetupProvider::production(
                IosSimulatorToolchainResolver::default(),
                cache.join("simulator-index.plist"),
            )),
        }
    }

    /// Nothing Trail writes into a Simulator may outlive Trail: a slim boot whose undo never ran is
    /// undone here, before any device is touched.
    pub(super) async fn recover_pending_work(&self) {
        self.adapter.recover_pending_slim_boots().await;
    }

    /// Both play the Mac's input through the same capture, so either answers the Mac's
    /// authorization.
    pub(super) fn microphone(&self) -> (DeviceNamespace, Arc<dyn MicrophoneProvider>) {
        let provider = IosSimulatorMicrophoneProvider::system(Some(self.host_microphone.clone()));
        (DeviceNamespace::IosSimulator, Arc::new(provider))
    }

    /// What of the Mac and its Simulators the application itself serves.
    pub(super) fn configure(&self, application: &mut DaemonApplicationConfiguration) {
        application.simulator_profile_store = self.profile_store.clone();
        application.simulator_profile_operations = Some(self.adapter.clone());
        application.microphone_driver = Some(self.microphone_driver.clone());
        application.host_camera_devices = Some(Arc::new(MacCameraChanges));
        application.platform_setup_providers.insert(0, self.setup.clone());
    }
}

/// The hooks are built on their own, before an app needs them.
fn warm_up(library: &IosHooksLibraryBuilder) {
    if !library.can_provide() {
        return;
    }
    let library = library.clone();
    tokio::spawn(async move {
        if let Err(error) = library.library().await {
            LOG.debug("iOS hooks warm-up build failed", &[("error", LogValue::error(&error))]);
        }
    });
}

/// System Audio Recording (the device's sound in a video) is asked only by the gesture that turns
/// the setting on; what creates a tap asks this gate first.
pub(super) fn system_audio() -> Arc<SystemAudioRecordingIntent> {
    let intent = Arc::new(SystemAudioRecordingIntent::new(Arc::new(SystemAudioTapProbe::run)));
    SystemAudioRecordingEnvironment::bind(intent.clone());
    intent
}

/// Previews, exports and still stretches of Captures, with the Mac's media frameworks and the 3D
/// drawing library kept beside this executable.
pub(super) fn capture_media_codec(data_directory: &Path) -> Arc<dyn CaptureMediaCodec> {
    let executable = std::env::current_exe()
        .inspect_err(|error| LOG.debug("Executable path unreadable", &[("error", LogValue::error(error))]))
        .ok();
    let fold = trail_fold_drawing::FoldDrawing::beside(executable.as_deref(), data_directory);
    Arc::new(trail_media_video::HostCaptureCodec::new(Some(Arc::new(fold))))
}

/// The Mac's cameras, for the Android Emulator's camera.
pub(super) fn host_cameras() -> Option<Arc<dyn HostCameraInventory>> {
    Some(Arc::new(SystemHostCameraInventory))
}

/// File and speech sources of the Android Emulator's microphone, rendered by the Mac.
pub(super) struct MacMicrophoneRenderer;

#[async_trait]
impl MicrophoneRenderer for MacMicrophoneRenderer {
    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>> {
        MicrophoneAudio::prepare(selection).await
    }
}

struct MacSoundPlayer(HostSoundPlayer);

impl SoundPlaying for MacSoundPlayer {
    fn play(&self, pcm: &[u8]) {
        self.0.play(pcm);
    }

    fn stop(&self) {
        self.0.stop();
    }
}

pub(super) fn mac_sound_player(output: Option<&str>) -> Arc<dyn SoundPlaying> {
    Arc::new(MacSoundPlayer(HostSoundPlayer::new(output.map(str::to_owned))))
}

/// Where devices and app instances play on the Mac.
pub(super) fn sound_outputs(
    owner: &str,
    has_simulators: bool,
    physical: Option<&super::ios_device_platform::IosDevicePlatform>,
    clock: SharedClock,
    instances: Arc<trail_instance::Instances>,
) -> DaemonSoundOutputs {
    let apps: Arc<dyn SoundOutputProvider> =
        Arc::new(trail_tools::PcmSoundOutputProvider::new(instances, Box::new(mac_sound_player), clock.clone()));
    let emulators: Arc<dyn SoundOutputProvider> = Arc::new(emulator_sound_output(
        owner,
        Box::new(|process_id, entry| {
            i32::try_from(process_id)
                .is_ok_and(|pid| trail_ios_toolchain::native::process_environment_contains(pid, entry))
        }),
        Box::new(mac_sound_player),
        clock.clone(),
    ));
    let simulators = has_simulators.then(|| -> (DeviceNamespace, Arc<dyn SoundOutputProvider>) {
        (DeviceNamespace::IosSimulator, Arc::new(IosSimulatorSoundOutputProvider::new(clock)))
    });
    let phones = physical.map(|platform| {
        let provider: Arc<dyn SoundOutputProvider> = platform.sound.clone();
        (DeviceNamespace::IosDevice, provider)
    });
    let excluded =
        [TrailMicrophoneDriver::DEVICE_UID, TrailMicrophoneDriver::FEED_UID, TrailMicrophoneDriver::SILENT_UID];
    DaemonSoundOutputs {
        provider: Arc::new(SoundOutputProviders::new(simulators.into_iter().chain(phones).chain([
            (DeviceNamespace::AndroidEmulator, emulators),
            (DeviceNamespace::IosInstance, apps.clone()),
            (DeviceNamespace::AndroidInstance, apps),
        ]))),
        routes_physical: trail_ios_device::IosDeviceAdapter::routes_sound_to_host,
        host: Arc::new(MacHostSoundOutputs::excluding(excluded.map(str::to_owned))),
    }
}

struct MacCameraChanges;

impl HostCameraDeviceChanges for MacCameraChanges {
    fn changes(&self) -> EventStream<()> {
        CameraHostCatalog::changes()
    }
}
