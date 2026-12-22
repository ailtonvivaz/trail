//! Transport-neutral daemon admission and life cycle authority.

mod accessibility;
mod action_batches;
mod captures;
mod applications;
mod camera;
mod connections;
mod crashes;
mod location;
mod deep_links;
mod network_events;
mod devices;
mod pairing;
mod posture;
mod react_native;
mod scenario_runs;
mod screen;
mod screen_streams;
mod shutdown;
mod signals;
mod tools;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::Duration;

use futures_util::future::join_all;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, DeviceId, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode,
    TrailResult, merged_signals,
};
use trail_daemon_runtime::{
    DaemonDeviceObservationSubscription, DaemonRuntimeService, DaemonSessionObservationSubscription,
};
use trail_daemon_services::{
    CaptureMediaCodec, DaemonApplicationIconStore, DaemonCaptureSettingsStore, DaemonCrashEvidenceProvider, DaemonDeepLinkStore,
    DaemonDeviceFrameStore, DaemonDeviceModelSource, DaemonDeviceModelStore, DaemonQuitSettingsStore,
    DaemonToolsetsStore, FilePhysicalDevicePreferencesStore, PhysicalDevicePreferencesController,
    UnavailableDeviceModelSource,
};
use trail_device::{
    DeviceDiscoverySnapshot, HostReadinessReport, ObservationPollException, SystemAudioPermission,
    SystemAudioRecordingIntent, WirelessOnPlugPolicy,
};
use trail_location::LocationGeoService;
use trail_logging::{Area, LogValue, Logger};
use trail_network::NetworkEventBroker;
use trail_runtime::{ScreenReaderState, SessionSnapshot};
use trail_wire::DaemonHealthSnapshot;

pub use screen_streams::{UnavailableWatchStreamRelay, WatchOpenError, WatchStreamRelay};
pub use shutdown::DaemonShutdownResult;
pub use signals::OBSERVER_CLIENT_INSTANCE_ID;

use crate::features::action_batches::ActionBatches;
use crate::features::camera::{Camera, RuntimeCameraBackend};
use crate::features::captures::Captures;
use crate::features::crashes::Crashes;
use crate::features::location::{Location, UnavailableLocationGeoService};
use crate::features::network_events::NetworkEvents;
use crate::features::scenario_runs::ScenarioRuns;
use crate::{DaemonCameraController, DaemonFeature, DeviceDriverDirectory, DeviceOccupants};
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
    /// Signals beyond the device catalog after which the host readiness may read differently.
    pub readiness_changes: Vec<ChangeSignal<()>>,
    /// The observations that still read on a timer, for the readiness report.
    pub poll_exceptions: Vec<ObservationPollException>,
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
            readiness_changes: Vec::new(),
            poll_exceptions: Vec::new(),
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
    captures: Arc<Captures>,
    camera: Arc<DaemonCameraController>,
    scenario_runs: Arc<ScenarioRuns>,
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
    /// Saved Deep Links changed through the daemon, per application id, for the `deepLinks` topic.
    deep_links_signal: ChangeSignal<String>,
    /// A device frame repair finished (a frame advisory of the host readiness may be gone), for the
    /// `hostReadiness` topic.
    frame_repair_signal: ChangeSignal<()>,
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
            readiness_changes,
            poll_exceptions,
            shutdown_stage_timeout,
        } = configuration;
        let action_batches = Arc::new(ActionBatches::new(stream_clock.clone()));
        features.push(action_batches.clone());
        let crashes = Arc::new(Crashes::new(crash_evidence_providers, &product_data_directory, &runtime));
        features.push(crashes.clone());
        let location = Arc::new(Location::new(runtime.clone(), location_geo, &product_data_directory));
        features.push(location.clone());
        let network_events = Arc::new(NetworkEvents::new(network_event_broker));
        features.push(network_events.clone());
        let captures = Arc::new(Captures::new(runtime.clone(), capture_media_codec, &product_data_directory));
        features.push(captures.clone());
        let camera = DaemonCameraController::new(runtime.clone(), Arc::new(RuntimeCameraBackend(runtime.clone())));
        features.push(Arc::new(Camera(camera.clone())));
        let scenario_runs =
            Arc::new(ScenarioRuns::new(runtime.clone(), stream_clock.clone(), &product_data_directory));
        features.push(scenario_runs.clone());
        Arc::new_cyclic(|me| Self {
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
            captures,
            camera,
            scenario_runs,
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
            deep_links_signal: ChangeSignal::new(),
            frame_repair_signal: ChangeSignal::new(),
            frame_repairs: Mutex::default(),
            device_follow: Mutex::default(),
            shutdown: Shutdown::new(shutdown_stage_timeout),
        })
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
    /// repair, or one of the signals the daemon was made with. Nothing here is a timer.
    pub fn host_readiness_changes(&self) -> EventStream<()> {
        let mut signals = vec![
            self.runtime.device_availability_changes(),
            self.runtime.adb_local_network_evidence_changes(),
            self.frame_repair_signal.changes(None),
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
