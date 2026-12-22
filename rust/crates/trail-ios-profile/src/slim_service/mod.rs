//! The slim boot and its undo, and what each device's profile actually is.

mod boot;
mod features;
mod recovery;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceObservedState, SimulatorHomeLayoutChange, SimulatorHomeLayoutStatus, SimulatorProfileConfiguring,
    SimulatorProfileState,
};
use trail_ios_toolchain::{LOG, SharedCommandExecutor, SimulatorCommand};
use trail_logging::LogValue;

pub use boot::SimulatorSlimBootPlan;

use crate::poster_gallery_reaper::DeviceDataDirectory;
use crate::{
    AppleWidgetMeter, PosterGalleryReaper, RuntimeLaunchdInventory, RuntimeLaunchdInventoryCache,
    SimulatorFeatureCatalog, SimulatorHomeLayoutStore, SimulatorLaunchdControl, SimulatorOverrideStore,
    SimulatorRuntimeCatalogParser, SimulatorRuntimeDescriptor, SlimJournal, core_simulator_data_directory,
};

/// Reads a Simulator's power state.
#[async_trait]
pub trait SimulatorPowerStateReading: Send + Sync {
    async fn observed_state(&self, udid: &str) -> Option<DeviceObservedState>;
}

/// Everything about the host the service takes for granted outside tests.
pub struct SimulatorSlimServiceOptions {
    pub xcrun_path: String,
    pub override_store_root: PathBuf,
    pub command_timeout: Duration,
    pub poster_reaper: PosterGalleryReaper,
    /// The gallery fills in while the guest settles, so one pass right after boot finds little.
    pub reap_delays: Vec<Duration>,
    pub device_data_directory: DeviceDataDirectory,
    pub widget_meter: AppleWidgetMeter,
}

impl Default for SimulatorSlimServiceOptions {
    fn default() -> Self {
        Self {
            xcrun_path: "/usr/bin/xcrun".to_owned(),
            override_store_root: PathBuf::from(SimulatorOverrideStore::DEFAULT_ROOT_DIRECTORY),
            command_timeout: Duration::from_secs(30),
            poster_reaper: PosterGalleryReaper::default(),
            reap_delays: [20, 60, 120].map(Duration::from_secs).to_vec(),
            device_data_directory: Arc::new(core_simulator_data_directory),
            widget_meter: AppleWidgetMeter::default(),
        }
    }
}

struct UndoTask {
    task: OwnedTask<()>,
    /// Closes when the task ends, however it ends.
    finished: watch::Receiver<()>,
}

#[derive(Default)]
struct State {
    runtimes_by_identifier: Option<HashMap<String, SimulatorRuntimeDescriptor>>,
    states: HashMap<String, SimulatorProfileState>,
    undo_tasks: HashMap<String, UndoTask>,
    reap_tasks: HashMap<String, OwnedTask<()>>,
    /// The boot of each device already slimmed when a Session opened on it, so a Session reopening
    /// on the same boot (reconnect, a second client) does not slim it again.
    slimmed_on_session_open: HashMap<String, String>,
}

struct Inner {
    configuration: Arc<dyn SimulatorProfileConfiguring>,
    catalog: Option<SimulatorFeatureCatalog>,
    journal: SlimJournal,
    command_executor: SharedCommandExecutor,
    power_state_reader: Arc<dyn SimulatorPowerStateReading>,
    inventories: Arc<RuntimeLaunchdInventoryCache>,
    home_layouts: SimulatorHomeLayoutStore,
    options: SimulatorSlimServiceOptions,
    state: Mutex<State>,
}

/// Runs the slim boot and its undo, and keeps what each device's profile actually is.
///
/// The shape is fixed by how `launchd_sim` works: it reads the override store once, when it
/// starts, and writes the store back from memory when it stops. So Trail writes the store while
/// the device is down, boots, and then clears the disabled bits from the running guest. The jobs
/// stay unloaded for this session (they are already not running) and the store the guest writes at
/// shutdown has nothing of Trail's in it. Outside Trail, in Xcode or at the next boot, the
/// Simulator is an ordinary one.
///
/// A device that is already running takes the other path: its jobs are unloaded directly and
/// nothing is written at all.
pub struct SimulatorSlimService {
    inner: Arc<Inner>,
}

impl SimulatorSlimService {
    pub fn new(
        configuration: Arc<dyn SimulatorProfileConfiguring>,
        data_directory: impl Into<PathBuf>,
        command_executor: SharedCommandExecutor,
        power_state_reader: Arc<dyn SimulatorPowerStateReading>,
        options: SimulatorSlimServiceOptions,
    ) -> Self {
        let data_directory = data_directory.into();
        // A build whose catalog does not read degrades to stock with a diagnostic; it never fails
        // a boot.
        let catalog = match SimulatorFeatureCatalog::bundled() {
            Ok(catalog) => Some(catalog),
            Err(error) => {
                LOG.debug(
                    "The Simulator feature catalog is unavailable; every device stays stock",
                    &[("cause", LogValue::error(&error))],
                );
                None
            }
        };
        Self {
            inner: Arc::new(Inner {
                configuration,
                catalog,
                journal: SlimJournal::new(&data_directory),
                command_executor,
                power_state_reader,
                inventories: Arc::default(),
                home_layouts: SimulatorHomeLayoutStore::with_device_data_directory(
                    &data_directory,
                    options.device_data_directory.clone(),
                ),
                options,
                state: Mutex::default(),
            }),
        }
    }

    pub fn has_catalog(&self) -> bool {
        self.inner.catalog.is_some()
    }

    pub fn state(&self, udid: &str) -> Option<SimulatorProfileState> {
        self.inner.state().states.get(udid).cloned()
    }

    /// Host pids of the running jobs this device's profile keeps off. Empty without a profile
    /// (nothing to watch, no crossing into the guest) or when the guest cannot be read.
    pub async fn profile_process_ids(&self, udid: &str) -> HashSet<i32> {
        let desired = self.state(udid).map(|state| state.desired_disabled).unwrap_or_default();
        if desired.is_empty() {
            return HashSet::new();
        }
        match self.inner.control(udid).running_process_ids(&desired.into_iter().collect()).await {
            Ok(pids) => pids,
            Err(error) => {
                LOG.debug(
                    "Could not list the profile's job processes; watching none",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                HashSet::new()
            }
        }
    }

    // The home screen layout, only because the person asked.

    pub fn home_layout_status(&self, udid: &str) -> SimulatorHomeLayoutStatus {
        self.inner.home_layouts.status(udid)
    }

    pub fn request_home_layout_change(
        &self,
        change: SimulatorHomeLayoutChange,
        udid: &str,
    ) -> TrailResult<SimulatorHomeLayoutStatus> {
        self.inner.home_layouts.request(change, udid)
    }

    pub fn cancel_home_layout_change(&self, udid: &str) -> TrailResult<SimulatorHomeLayoutStatus> {
        self.inner.home_layouts.cancel_pending(udid)
    }

    /// The layout status, with what Apple's widgets hold now when the device runs.
    pub async fn home_layout_status_measured(&self, udid: &str) -> SimulatorHomeLayoutStatus {
        let mut status = self.inner.home_layouts.status(udid);
        let meter = self.inner.options.widget_meter.clone();
        let udid = udid.to_owned();
        status.apple_widgets_footprint_bytes =
            tokio::task::spawn_blocking(move || meter.apple_widgets_footprint(&udid))
                .await
                .unwrap_or_else(|error| {
                    LOG.debug("Measuring the widgets did not finish", &[("cause", LogValue::error(&error))]);
                    None
                });
        status
    }

    /// Applies a layout change the person asked for. The device must be down: this runs in the
    /// boot path, before `simctl boot`, whether or not the Simulator boots slim.
    pub fn apply_pending_home_layout_change(&self, udid: &str) -> Option<SimulatorHomeLayoutChange> {
        self.inner.home_layouts.apply_pending(udid)
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn record(&self, udid: &str, state: SimulatorProfileState) {
        self.state().states.insert(udid.to_owned(), state);
    }

    /// Adds what this person turned back on for this device, with why.
    async fn enrich(&self, state: SimulatorProfileState, udid: &str) -> SimulatorProfileState {
        let settings = self.configuration.settings(udid).await;
        if settings.enablement_reasons.is_empty() {
            return state;
        }
        state.with_live_enabled_features(settings.enablement_reasons)
    }

    fn control(&self, udid: &str) -> SimulatorLaunchdControl {
        SimulatorLaunchdControl::new(udid, self.command_executor.clone())
            .xcrun_path(self.options.xcrun_path.clone())
            .call_timeout(self.options.command_timeout)
    }

    fn override_store(&self, udid: &str) -> SimulatorOverrideStore {
        SimulatorOverrideStore::with_root(udid, self.options.override_store_root.clone())
    }

    fn clear_journal(&self, udid: &str) {
        if let Err(error) = self.journal.clear(udid) {
            LOG.debug(
                "Could not clear the slim journal entry",
                &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
            );
        }
    }

    async fn inventory(&self, runtime: &SimulatorRuntimeDescriptor) -> TrailResult<RuntimeLaunchdInventory> {
        let inventories = self.inventories.clone();
        let runtime = runtime.clone();
        tokio::task::spawn_blocking(move || inventories.inventory(&runtime.build, &runtime.root))
            .await
            .map_err(|error| {
                TrailError::new(TrailErrorCode::Internal, "Reading the Simulator runtime did not finish.")
                    .detail("cause", error.to_string())
            })?
    }

    /// Runtime roots come from simctl because they are cryptex mounts whose path changes with
    /// every runtime update; they are read once per process.
    async fn runtime(&self, identifier: &str) -> Option<SimulatorRuntimeDescriptor> {
        if let Some(cached) = &self.state().runtimes_by_identifier {
            return cached.get(identifier).cloned();
        }
        match self.list_runtimes().await {
            Ok(descriptors) => {
                let mut by_identifier = HashMap::new();
                for descriptor in descriptors {
                    by_identifier.entry(descriptor.identifier.clone()).or_insert(descriptor);
                }
                let found = by_identifier.get(identifier).cloned();
                self.state().runtimes_by_identifier = Some(by_identifier);
                found
            }
            Err(error) => {
                LOG.debug(
                    "Could not resolve the Simulator runtime; the device stays stock",
                    &[("runtime", LogValue::private(identifier)), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    async fn list_runtimes(&self) -> TrailResult<Vec<SimulatorRuntimeDescriptor>> {
        let command =
            SimulatorCommand::new(self.options.xcrun_path.clone(), ["simctl", "list", "runtimes", "--json"]);
        let result = self.command_executor.run(command, self.options.command_timeout).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not list the iOS Simulator runtimes.",
            )
            .retryable(true));
        }
        SimulatorRuntimeCatalogParser::parse(result.standard_output.as_bytes())
    }
}
