//! Transport-neutral daemon admission and life cycle authority.

mod accessibility;
mod action_batches;
mod applications;
mod camera;
mod captures;
mod connections;
mod crashes;
mod deep_links;
mod devices;
mod location;
mod microphone;
mod network_events;
mod network_sharing;
mod network_traffic;
mod pairing;
mod platform_setup;
mod posture;
mod react_native;
mod scenario_runs;
mod screen;
mod screen_streams;
mod shutdown;
mod signals;
mod sound_output;
mod tools;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use futures_util::future::join_all;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, DeviceId, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode,
    TrailResult, merged_signals,
};
use trail_daemon_runtime::{
    DaemonDeviceObservationSubscription, DaemonRuntimeService, DaemonSessionObservationSubscription,
};
use trail_daemon_services::{
    CaptureMediaCodec, DaemonApplicationIconStore, DaemonCaptureSettingsStore, DaemonCrashEvidenceProvider,
    DaemonDeepLinkStore, DaemonDeviceFrameStore, DaemonDeviceModelSource, DaemonDeviceModelStore,
    DaemonQuitSettingsStore, DaemonToolsetsStore, FilePhysicalDevicePreferencesStore,
    PhysicalDevicePreferencesController, UnavailableDeviceModelSource, UnavailableWebMirrorListener,
    WebMirrorListening, WebMirrorService,
};
use trail_device::{
    DeviceDiscoverySnapshot, HostReadinessReport, ObservationPollException, PlatformSetupProvider,
    SimulatorProfileConfiguring, SimulatorProfileOperating, StaticSimulatorProfileConfiguration, SystemAudioPermission,
    SystemAudioRecordingIntent, WirelessOnPlugPolicy,
};
use trail_location::LocationGeoService;
use trail_logging::{Area, LogValue, Logger};
use trail_network::{
    NetworkEventBroker, NetworkSharingListener, NetworkSharingListenerConfiguration, NetworkSharingService,
    NetworkSharingServiceConfiguration,
};
use trail_runtime::{ScreenReaderState, SessionSnapshot};
use trail_tools::{
    MicrophoneController, MicrophoneHooks, MicrophoneProvider, MicrophoneSelection, SessionGenerationCompanion,
};
use trail_wire::DaemonHealthSnapshot;

pub use screen_streams::{UnavailableWatchStreamRelay, WatchOpenError, WatchStreamRelay};
pub(crate) use shutdown::DaemonWork;
pub use shutdown::{DaemonShutdownResult, DaemonWorkPermit};
pub use signals::OBSERVER_CLIENT_INSTANCE_ID;

use crate::features::action_batches::ActionBatches;
use crate::features::camera::{Camera, RuntimeCameraBackend};
use crate::features::captures::Captures;
use crate::features::crashes::Crashes;
use crate::features::location::{Location, UnavailableLocationGeoService};
use crate::features::microphone::{DaemonMicrophoneSessions, Microphone};
use crate::features::microphone_presets::DaemonMicrophonePresetStore;
use crate::features::network_events::NetworkEvents;
use crate::features::network_traffic::{DaemonNetworkTrafficController, NetworkTraffic, NetworkTrafficConfiguration};
use crate::features::platform_setup::PlatformSetup;
use crate::features::scenario_runs::ScenarioRuns;
use crate::features::session_companions::SessionCompanions;
use crate::features::simulator_profile::DaemonSimulatorProfileController;
use crate::features::sound_output::SoundOutputs;
use crate::{
    DaemonCameraController, DaemonFeature, DaemonMicrophoneDriverControlling, DaemonSoundOutputs,
    DeviceDriverDirectory, DeviceOccupants, PlatformSetupDiskSpace, PlatformSetupNetworkMonitoring,
    PlatformSetupService, PlatformSetupServiceConfiguration,
};
pub use camera::HostCameraDeviceChanges;
use camera::HostCameraGrants;
use react_native::MetroProcessExits;
use shutdown::Shutdown;
use signals::DeviceSignals;

static LOG: Logger = Logger::new(Area::Daemon, "application");

/// A stage of the shutdown that awaits a close the daemon does not fully control ends here.
const SHUTDOWN_STAGE_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonLifecyclePhase {
    Accepting,
    Draining,
    Stopped,
}

impl DaemonLifecyclePhase {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Accepting => "accepting",
            Self::Draining => "draining",
            Self::Stopped => "stopped",
        }
    }
}

/// What the daemon holds for microphones.
struct MicrophoneParts {
    controller: MicrophoneController,
    sessions: Arc<DaemonMicrophoneSessions>,
    provider: Option<Arc<dyn MicrophoneProvider>>,
    driver: Option<Arc<dyn DaemonMicrophoneDriverControlling>>,
    presets: Arc<DaemonMicrophonePresetStore>,
    grant_signal: ChangeSignal<()>,
    /// Trail Microphone was installed or removed, or open simulators were restarted after it.
    driver_signal: ChangeSignal<()>,
}

impl MicrophoneParts {
    fn new(
        runtime: Arc<DaemonRuntimeService>,
        captures: Arc<Captures>,
        clock: SharedClock,
        product_data_directory: &std::path::Path,
        provider: Option<Arc<dyn MicrophoneProvider>>,
        driver: Option<Arc<dyn DaemonMicrophoneDriverControlling>>,
    ) -> Self {
        let presets = Arc::new(DaemonMicrophonePresetStore::new(product_data_directory));
        let recent = presets.clone();
        let hooks = MicrophoneHooks {
            on_event: Box::new(move |device_id, event| captures.append_microphone(device_id, event)),
            on_heard: Box::new(move |selection| record_heard(&recent, selection.clone())),
        };
        let controller = MicrophoneController::new(provider.clone(), clock, Arc::new(unix_seconds), hooks);
        Self {
            sessions: DaemonMicrophoneSessions::new(runtime, controller.clone()),
            controller,
            provider,
            driver,
            presets,
            grant_signal: ChangeSignal::new(),
            driver_signal: ChangeSignal::new(),
        }
    }
}

fn unix_seconds() -> f64 {
    // A clock before 1970 reads as the epoch.
    SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0.0, |elapsed| elapsed.as_secs_f64())
}

/// What the app heard joins its recent sources, away from the event's delivery.
fn record_heard(presets: &Arc<DaemonMicrophonePresetStore>, selection: MicrophoneSelection) {
    let (presets, time) = (presets.clone(), unix_seconds());
    let record = move || {
        if let Err(error) = presets.record_use(&selection, time) {
            MICROPHONE_PRESETS_LOG
                .debug("Could not record a recent microphone source", &[("error", LogValue::error(&error))]);
        }
    };
    match tokio::runtime::Handle::try_current() {
        Ok(handle) => drop(handle.spawn_blocking(record)),
        // No runtime to hand it to (a callback of the host's audio thread): written here.
        Err(_) => record(),
    }
}

static MICROPHONE_PRESETS_LOG: Logger = Logger::new(Area::Daemon, "microphone-presets");

/// What a [`DaemonApplication`] is made of.
pub struct DaemonApplicationConfiguration {
    pub runtime: Arc<DaemonRuntimeService>,
    /// One monotonic timebase for every stream connection owned by this daemon process.
    pub stream_clock: SharedClock,
    pub product_data_directory: PathBuf,
    pub device_frame_cache_directory: PathBuf,
    pub device_model_source: Arc<dyn DaemonDeviceModelSource>,
    /// How the screen of a device that another Trail on this computer holds is watched.
    pub watch_stream_relay: Arc<dyn WatchStreamRelay>,
    /// The daemon-wide settings of physical devices, sharing the adapters' policy.
    pub physical_device_preferences: Arc<PhysicalDevicePreferencesController>,
    /// Whether the user asked for the device's sound, and what the system answered.
    pub system_audio: Arc<SystemAudioRecordingIntent>,
    /// What tells the daemon about crashes on each platform; with none, nothing is collected.
    pub crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
    /// Draws Capture previews and framed exports and reads videos; `None` on a host without it.
    pub capture_media_codec: Option<Arc<dyn CaptureMediaCodec>>,
    /// Place search, address lookup and road routing; by default a host with no map resolver.
    pub location_geo: Arc<dyn LocationGeoService>,
    /// Where each traffic's live events go, for the streams and flow queries that read them.
    pub network_event_broker: Arc<NetworkEventBroker>,
    /// The parts of the daemon that keep devices busy.
    pub features: Vec<Arc<dyn DaemonFeature>>,
    /// Passive work bound to the Session generations of a device namespace.
    pub session_generation_companions: Vec<Arc<dyn SessionGenerationCompanion>>,
    /// Signals beyond the device catalog after which the host readiness may read differently.
    pub readiness_changes: Vec<ChangeSignal<()>>,
    /// The observations that still read on a timer, for the readiness report.
    pub poll_exceptions: Vec<ObservationPollException>,
    /// Tells when a camera of the host is plugged in or out; `None` where nothing tells.
    pub host_camera_devices: Option<Arc<dyn HostCameraDeviceChanges>>,
    /// Chooses what a device's microphone hears; with none, no device offers a source.
    pub microphone_provider: Option<Arc<dyn MicrophoneProvider>>,
    /// The host's Trail Microphone driver; `None` on a host without it.
    pub microphone_driver: Option<Arc<dyn DaemonMicrophoneDriverControlling>>,
    /// Routes and measures what the devices play on the host; by default their sound stays as it is.
    pub sound_outputs: DaemonSoundOutputs,
    /// How Trail runs iOS Simulators; by default a host with no profile store.
    pub simulator_profile_store: Arc<dyn SimulatorProfileConfiguring>,
    /// The platform that applies a profile; `None` on a host without iOS Simulators.
    pub simulator_profile_operations: Option<Arc<dyn SimulatorProfileOperating>>,
    /// One per platform that can be set up from the daemon (`/v0/platform-setup`).
    pub platform_setup_providers: Vec<Arc<dyn PlatformSetupProvider>>,
    /// Whether the host is online; `None` where nothing tells.
    pub platform_setup_network: Option<Arc<dyn PlatformSetupNetworkMonitoring>>,
    /// Free space on the system volume; by default a host that reports none.
    pub platform_setup_disk_space: PlatformSetupDiskSpace,
    /// Serves the mirror page to this computer's browsers; by default a daemon that serves none.
    pub web_mirror_listener: Arc<dyn WebMirrorListening>,
    pub shutdown_stage_timeout: Duration,
}

impl DaemonApplicationConfiguration {
    pub fn new(runtime: Arc<DaemonRuntimeService>, product_data_directory: PathBuf, cache_directory: PathBuf) -> Self {
        let physical_device_preferences = Arc::new(PhysicalDevicePreferencesController::new(
            Arc::new(FilePhysicalDevicePreferencesStore::new(&product_data_directory)),
            Arc::new(WirelessOnPlugPolicy::default()),
            runtime.local_network().clone(),
        ));
        Self {
            runtime,
            stream_clock: ContinuousRuntimeClock::shared(),
            physical_device_preferences,
            system_audio: Arc::new(SystemAudioRecordingIntent::new(Arc::new(|| SystemAudioPermission::NotDetermined))),
            product_data_directory,
            device_frame_cache_directory: cache_directory,
            device_model_source: Arc::new(UnavailableDeviceModelSource),
            watch_stream_relay: Arc::new(UnavailableWatchStreamRelay),
            crash_evidence_providers: Vec::new(),
            capture_media_codec: None,
            location_geo: Arc::new(UnavailableLocationGeoService),
            network_event_broker: Arc::new(NetworkEventBroker::new()),
            features: Vec::new(),
            session_generation_companions: Vec::new(),
            readiness_changes: Vec::new(),
            poll_exceptions: Vec::new(),
            host_camera_devices: None,
            microphone_provider: None,
            microphone_driver: None,
            sound_outputs: DaemonSoundOutputs::default(),
            simulator_profile_store: Arc::new(StaticSimulatorProfileConfiguration::default()),
            simulator_profile_operations: None,
            platform_setup_providers: Vec::new(),
            platform_setup_network: None,
            platform_setup_disk_space: Arc::new(|| None),
            web_mirror_listener: Arc::new(UnavailableWebMirrorListener),
            shutdown_stage_timeout: SHUTDOWN_STAGE_TIMEOUT,
        }
    }
}

/// Admits work while the daemon accepts it, closes every owner of a device before that device
/// stops, and puts everything down in order when the daemon stops.
pub struct DaemonApplication {
    me: Weak<Self>,
    runtime: Arc<DaemonRuntimeService>,
    stream_clock: SharedClock,
    product_data_directory: PathBuf,
    watch_stream_relay: Arc<dyn WatchStreamRelay>,
    physical_device_preferences: Arc<PhysicalDevicePreferencesController>,
    features: Vec<Arc<dyn DaemonFeature>>,
    readiness_changes: Vec<ChangeSignal<()>>,
    poll_exceptions: Vec<ObservationPollException>,
    occupants: DeviceOccupants,
    action_batches: Arc<ActionBatches>,
    crashes: Arc<Crashes>,
    location: Arc<Location>,
    network_events: Arc<NetworkEvents>,
    network_traffic: Arc<NetworkTraffic>,
    network_sharing: Arc<NetworkSharingService>,
    web_mirror: Arc<WebMirrorService>,
    captures: Arc<Captures>,
    camera: Arc<DaemonCameraController>,
    microphone: MicrophoneParts,
    sound_outputs: Arc<SoundOutputs>,
    scenario_runs: Arc<ScenarioRuns>,
    simulator_profile: DaemonSimulatorProfileController,
    platform_setup: PlatformSetupService,
    /// Who uses each device (`deviceDrivers` topic and its REST twin).
    device_drivers: Arc<DeviceDriverDirectory>,
    device_frames: DaemonDeviceFrameStore,
    device_models: DaemonDeviceModelStore,
    application_icons: DaemonApplicationIconStore,
    deep_links: DaemonDeepLinkStore,
    quit_settings: DaemonQuitSettingsStore,
    capture_settings: DaemonCaptureSettingsStore,
    toolsets: DaemonToolsetsStore,
    signals: DeviceSignals,
    metro_exits: MetroProcessExits,
    host_camera_grants: HostCameraGrants,
    host_camera_devices: Option<Arc<dyn HostCameraDeviceChanges>>,
    /// Saved Deep Links changed through the daemon, per application id, for the `deepLinks` topic.
    deep_links_signal: ChangeSignal<String>,
    /// A device frame repair finished (a frame advisory of the host readiness may be gone), for the
    /// `hostReadiness` topic.
    frame_repair_signal: ChangeSignal<()>,
    preparation_signal: ChangeSignal<()>,
    /// Orders the shell repairs of one device: two confirmed repairs of one AVD never interleave.
    frame_repairs: Mutex<HashMap<DeviceId, Arc<tokio::sync::Mutex<()>>>>,
    /// Follows started devices and this daemon's ownership.
    device_follow: Mutex<Option<OwnedTask<()>>>,
    shutdown: Shutdown,
}

impl fmt::Debug for DaemonApplication {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DaemonApplication")
            .field("daemon_boot_id", &self.runtime.daemon_boot_id())
            .field("phase", &self.lifecycle_phase())
            .finish_non_exhaustive()
    }
}

impl DaemonApplication {
    pub fn new(configuration: DaemonApplicationConfiguration) -> Arc<Self> {
        let DaemonApplicationConfiguration {
            runtime,
            stream_clock,
            product_data_directory,
            device_frame_cache_directory,
            device_model_source,
            watch_stream_relay,
            physical_device_preferences,
            system_audio,
            crash_evidence_providers,
            location_geo,
            network_event_broker,
            capture_media_codec,
            mut features,
            session_generation_companions,
            mut readiness_changes,
            poll_exceptions,
            host_camera_devices,
            microphone_provider,
            microphone_driver,
            sound_outputs,
            simulator_profile_store,
            simulator_profile_operations,
            platform_setup_providers,
            platform_setup_network,
            platform_setup_disk_space,
            web_mirror_listener,
            shutdown_stage_timeout,
        } = configuration;
        let action_batches = Arc::new(ActionBatches::new(stream_clock.clone()));
        features.push(action_batches.clone());
        features.push(Arc::new(SessionCompanions::new(runtime.clone(), session_generation_companions)));
        let crashes = Arc::new(Crashes::new(crash_evidence_providers, &product_data_directory, &runtime));
        features.push(crashes.clone());
        let location = Arc::new(Location::new(runtime.clone(), location_geo, &product_data_directory));
        features.push(location.clone());
        // Listening starts when the composition restores it, never here.
        let network_sharing = NetworkSharingService::new(NetworkSharingServiceConfiguration::new(
            product_data_directory.join("runtime").join("network-sharing"),
            NetworkSharingListener::new(NetworkSharingListenerConfiguration::default()),
        ));
        let web_mirror = WebMirrorService::new(
            &product_data_directory.join("runtime").join("web-mirror"),
            web_mirror_listener,
            stream_clock.clone(),
        );
        let traffic_configuration = NetworkTrafficConfiguration::new(
            runtime.clone(),
            network_event_broker.clone(),
            product_data_directory.clone(),
            stream_clock.clone(),
        );
        let network_traffic = Arc::new(NetworkTraffic {
            controller: DaemonNetworkTrafficController::new(traffic_configuration),
            condition_signal: ChangeSignal::new(),
        });
        features.push(network_traffic.clone());
        let network_events = Arc::new(NetworkEvents::new(network_event_broker));
        features.push(network_events.clone());
        let captures = Arc::new(Captures::new(runtime.clone(), capture_media_codec, &product_data_directory));
        features.push(captures.clone());
        let camera = DaemonCameraController::new(runtime.clone(), Arc::new(RuntimeCameraBackend(runtime.clone())));
        features.push(Arc::new(Camera(camera.clone())));
        let microphone = MicrophoneParts::new(
            runtime.clone(),
            captures.clone(),
            stream_clock.clone(),
            &product_data_directory,
            microphone_provider,
            microphone_driver,
        );
        features.push(Arc::new(Microphone(microphone.sessions.clone())));
        let sound_outputs =
            Arc::new(SoundOutputs::new(runtime.clone(), sound_outputs, &product_data_directory, stream_clock.clone()));
        features.push(sound_outputs.clone());
        let scenario_runs = Arc::new(ScenarioRuns::new(runtime.clone(), stream_clock.clone(), &product_data_directory));
        features.push(scenario_runs.clone());
        let simulator_profile = DaemonSimulatorProfileController::new(
            simulator_profile_store,
            simulator_profile_operations,
            stream_clock.clone(),
        );
        let mut setup = PlatformSetupServiceConfiguration::new(&product_data_directory);
        setup.providers = platform_setup_providers;
        setup.network = platform_setup_network;
        setup.disk_space = platform_setup_disk_space;
        let platform_setup = PlatformSetupService::new(setup);
        features.push(Arc::new(PlatformSetup(platform_setup.clone())));
        readiness_changes.push(platform_setup.structural_signal());
        let application = Arc::new_cyclic(|me| Self {
            me: me.clone(),
            device_drivers: DeviceDriverDirectory::new(stream_clock.clone(), runtime.clone()),
            runtime,
            metro_exits: MetroProcessExits::new(stream_clock.clone()),
            stream_clock,
            watch_stream_relay,
            physical_device_preferences,
            features,
            readiness_changes,
            poll_exceptions,
            occupants: DeviceOccupants::new(),
            action_batches,
            crashes,
            location,
            network_events,
            network_traffic,
            network_sharing,
            web_mirror,
            captures,
            camera,
            microphone,
            sound_outputs,
            scenario_runs,
            simulator_profile,
            platform_setup,
            device_frames: DaemonDeviceFrameStore::new(device_frame_cache_directory),
            device_models: DaemonDeviceModelStore::new(device_model_source),
            application_icons: DaemonApplicationIconStore::new(),
            deep_links: DaemonDeepLinkStore::new(&product_data_directory),
            quit_settings: DaemonQuitSettingsStore::new(&product_data_directory),
            capture_settings: DaemonCaptureSettingsStore::new(&product_data_directory, system_audio),
            toolsets: DaemonToolsetsStore::new(&product_data_directory),
            product_data_directory,
            signals: DeviceSignals::default(),
            host_camera_grants: HostCameraGrants::default(),
            host_camera_devices,
            deep_links_signal: ChangeSignal::new(),
            preparation_signal: ChangeSignal::new(),
            frame_repair_signal: ChangeSignal::new(),
            frame_repairs: Mutex::default(),
            device_follow: Mutex::default(),
            shutdown: Shutdown::new(shutdown_stage_timeout),
        });
        let host: Arc<dyn trail_instance::InstanceLifecycle> = application.clone();
        application.runtime.instances().bind_host(Arc::downgrade(&host));
        application
    }

    /// The application a background source works for, while the daemon has it.
    fn alive(me: &Weak<Self>) -> TrailResult<Arc<Self>> {
        me.upgrade().ok_or_else(|| {
            TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is draining or stopped.").retryable(true)
        })
    }

    pub fn runtime(&self) -> &Arc<DaemonRuntimeService> {
        &self.runtime
    }

    pub fn daemon_boot_id(&self) -> &str {
        self.runtime.daemon_boot_id()
    }

    pub fn stream_clock(&self) -> &SharedClock {
        &self.stream_clock
    }

    pub fn device_drivers(&self) -> &Arc<DeviceDriverDirectory> {
        &self.device_drivers
    }

    pub fn physical_device_preferences(&self) -> &PhysicalDevicePreferencesController {
        &self.physical_device_preferences
    }

    /// What quitting Trail Desktop does (`quit-settings.json`).
    pub fn quit_settings(&self) -> &DaemonQuitSettingsStore {
        &self.quit_settings
    }

    /// The mirror page for this computer's browsers: the composition calls `restore` once the daemon
    /// is ready and `stop_listening` when it shuts down.
    pub fn web_mirror(&self) -> &Arc<WebMirrorService> {
        &self.web_mirror
    }

    pub(crate) fn device_frames(&self) -> &DaemonDeviceFrameStore {
        &self.device_frames
    }

    pub(crate) fn weak(&self) -> Weak<Self> {
        self.me.clone()
    }

    /// What the person chose for Captures (`capture-settings.json`).
    pub fn capture_settings(&self) -> &DaemonCaptureSettingsStore {
        &self.capture_settings
    }

    /// How Trail runs iOS Simulators.
    pub fn simulator_profile(&self) -> &DaemonSimulatorProfileController {
        &self.simulator_profile
    }

    /// Which toolsets are enabled (`toolsets.json`), identically from every surface.
    pub fn toolsets(&self) -> &DaemonToolsetsStore {
        &self.toolsets
    }

    pub fn product_data_directory(&self) -> &std::path::Path {
        &self.product_data_directory
    }

    pub fn lifecycle_phase(&self) -> DaemonLifecyclePhase {
        self.shutdown.phase()
    }

    /// Fails `daemon_unavailable` once the daemon stops admitting work.
    pub fn require_admission(&self) -> TrailResult<()> {
        if self.lifecycle_phase() == DaemonLifecyclePhase::Accepting {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is draining or stopped.").retryable(true))
    }

    pub async fn health(&self) -> DaemonHealthSnapshot {
        DaemonHealthSnapshot {
            daemon_boot_id: self.runtime.daemon_boot_id().to_owned(),
            adapters: self.runtime.adapter_health().await,
        }
    }

    pub async fn discover_devices(&self) -> TrailResult<DeviceDiscoverySnapshot> {
        self.require_admission()?;
        Ok(self.runtime.discover_devices().await)
    }

    pub async fn screen_reader_states(&self) -> TrailResult<HashMap<DeviceId, ScreenReaderState>> {
        self.require_admission()?;
        Ok(self.runtime.screen_reader_states().await)
    }

    pub async fn host_readiness(&self) -> TrailResult<HostReadinessReport> {
        self.require_admission()?;
        self.runtime.host_readiness(self.poll_exceptions.clone()).await
    }

    /// A signal each time the host readiness may read differently: a device appeared or went (the
    /// catalog), another Trail took or let go of one, the adb local-network evidence, a frame
    /// repair, iPhone preparation, the host's microphone grant, or one of the signals the daemon was made with. Nothing here is a timer.
    pub fn host_readiness_changes(&self) -> EventStream<()> {
        let mut signals = vec![
            self.runtime.device_availability_changes(),
            self.runtime.adb_local_network_evidence_changes(),
            self.preparation_signal.changes(None),
            self.frame_repair_signal.changes(None),
            self.microphone.grant_signal.changes(None),
        ];
        signals.extend(self.readiness_changes.iter().map(|signal| signal.changes(None)));
        merged_signals(signals)
    }

    pub fn session_snapshots(&self) -> TrailResult<Vec<SessionSnapshot>> {
        self.require_admission()?;
        Ok(self.runtime.session_snapshots())
    }

    pub fn open_session_observation(&self) -> TrailResult<DaemonSessionObservationSubscription> {
        self.require_admission()?;
        Ok(self.runtime.open_session_observation())
    }

    pub async fn open_device_observation(&self) -> TrailResult<DaemonDeviceObservationSubscription> {
        self.require_admission()?;
        Ok(self.runtime.open_device_observation().await)
    }

    /// Follows the devices: ownership kept without a Session goes when its device stops, and every
    /// feature hears which devices there are. Does nothing the second time.
    pub async fn start_device_follow(&self) {
        if self.lifecycle_phase() != DaemonLifecyclePhase::Accepting || self.device_follow().is_some() {
            return;
        }
        // What a platform lacks can change outside Trail (a simulator created elsewhere).
        self.platform_setup.start_observing_providers();
        let observation = self.runtime.open_device_observation().await;
        let mut owned = self.runtime.owned_devices();
        let me = self.me.clone();
        let mut latest = observation.initial.clone();
        let follow = OwnedTask::spawn(async move {
            // The whole subscription: its reader and relays stop when it is dropped.
            let mut observation = observation;
            let Some(application) = me.upgrade() else { return };
            application.crashes.start_expiry();
            application.tell_features(&latest).await;
            drop(application);
            let mut owned_now = BTreeSet::new();
            loop {
                // Also on an ownership change: a device taken while stopped (an open that failed)
                // yields no new snapshot, and would otherwise stay owned.
                let observed = tokio::select! {
                    snapshot = observation.updates.next() => match snapshot {
                        Some(snapshot) => { latest = snapshot; true }
                        None => return,
                    },
                    devices = owned.next() => match devices {
                        Some(devices) => { owned_now = devices; false }
                        None => return,
                    },
                };
                let Some(application) = me.upgrade() else { return };
                if observed {
                    application.tell_features(&latest).await;
                }
                application.runtime.release_ownership_of_stopped_devices(&latest).await;
                application.crashes.watch_owned(&owned_now);
            }
        });
        let mut current = self.device_follow();
        // Shutdown, or another caller, may have come first while the observation opened.
        if current.is_none() && self.lifecycle_phase() == DaemonLifecyclePhase::Accepting {
            *current = Some(follow);
            self.sound_outputs.start_following();
        } else {
            LOG.debug(
                "Device follow not needed any more",
                &[("phase", LogValue::public(self.lifecycle_phase().as_str()))],
            );
        }
    }

    fn device_follow(&self) -> std::sync::MutexGuard<'_, Option<OwnedTask<()>>> {
        self.device_follow.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn tell_features(&self, snapshot: &DeviceDiscoverySnapshot) {
        join_all(self.features.iter().map(|feature| feature.devices_observed(snapshot))).await;
    }

    /// The devices this daemon is stopping now (the catalog's `stopping` display state).
    pub fn stopping_device_ids(&self) -> HashSet<DeviceId> {
        self.runtime.stopping_device_ids()
    }
}
