//! The one reader of a generation's large device tables: the process list (`listprocesses`,
//! appservice), the process list with the foreground flag (instruments `deviceinfo`) and the
//! installed apps (installation proxy). Every other operation goes straight to the generation.
//!
//! Several consumers read the same tables on their own (the application context, the crash watch,
//! the log companion, the accessibility pid lookup, the application operations), and each reading
//! costs the phone ~0.7 s for ~600 processes. The tunnel can drop in a loop when those readings pile
//! up on one service. Here a reading that is already running is shared: whoever asks while it runs
//! gets the same answer, and the device is read once. Nothing is cached past the reading. A reading
//! that began before Trail last changed the device (launch, signal, install, uninstall) is never
//! joined, and whoever was waiting for it gets a new one: an answer can be older than the call,
//! never older than Trail's own last action.
//!
//! Every reading is counted and logged (debug) with its kind, duration, size and the generation's
//! running total, so a measurement counts readings and not only tunnel drops.
//!
//! A change in the set of application processes seen by a foreground reading is signalled
//! (`application_process_changes`): an app opened by a tap shows there, and the crash watch re-reads
//! on it instead of re-reading on every input.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::time::Instant;
use trail_base::{Capabilities, CapabilityRequest, EventStream, OnDrop, capability_of};
use trail_ios_shared::IosSignalBroadcast;
use trail_logging::{Area, LogValue, Logger};

use crate::{
    IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceFileDomain,
    IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceLaunchedProcess, IosDeviceProcess,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceSignal, IosDeviceSignalDelivery, IosDeviceSingleFlight,
};

static LOG: Logger = Logger::new(Area::Ios, "device-reads");

/// The kinds of shared reading.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceReadKind {
    Processes,
    ForegroundProcesses,
    InstalledApps,
    InstalledAppsWithHidden,
}

impl IosDeviceReadKind {
    fn log_text(self) -> &'static str {
        match self {
            Self::Processes => "processes",
            Self::ForegroundProcesses => "foregroundProcesses",
            Self::InstalledApps => "installedApps",
            Self::InstalledAppsWithHidden => "installedAppsWithHidden",
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

type Counts = Arc<Mutex<HashMap<IosDeviceReadKind, u64>>>;

/// The services under a shared reader, for a cast to another service trait.
trait UnderSharedReads: Send + Sync {
    fn under(&self) -> Arc<dyn IosDeviceServices>;
}

pub struct IosDeviceSharedReads {
    base: Arc<dyn IosDeviceServices>,
    udid: String,
    processes: IosDeviceSingleFlight<Vec<IosDeviceProcess>>,
    foreground: IosDeviceSingleFlight<Vec<IosDeviceForegroundProcess>>,
    installed: IosDeviceSingleFlight<Vec<IosDeviceInstalledApp>>,
    installed_with_hidden: IosDeviceSingleFlight<Vec<IosDeviceInstalledApp>>,
    counts: Counts,
    /// Bumped when one of Trail's changes to the device ends; a reading started before it is not
    /// shared after it.
    change_epoch: AtomicU64,
    last_application_pids: Mutex<Option<HashSet<u32>>>,
    application_process_signal: IosSignalBroadcast,
}

impl Capabilities for IosDeviceSharedReads {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn UnderSharedReads>(|| self.clone());
    }
}

impl UnderSharedReads for IosDeviceSharedReads {
    fn under(&self) -> Arc<dyn IosDeviceServices> {
        self.base.clone()
    }
}

impl IosDeviceSharedReads {
    pub fn new(base: Arc<dyn IosDeviceServices>, udid: impl Into<String>) -> Self {
        Self {
            base,
            udid: udid.into(),
            processes: IosDeviceSingleFlight::new(),
            foreground: IosDeviceSingleFlight::new(),
            installed: IosDeviceSingleFlight::new(),
            installed_with_hidden: IosDeviceSingleFlight::new(),
            counts: Counts::default(),
            change_epoch: AtomicU64::new(0),
            last_application_pids: Mutex::new(None),
            application_process_signal: IosSignalBroadcast::new(),
        }
    }

    /// The generation's own services; operations that are not shared, and casts to other service
    /// traits (`IosCoreDeviceInvoking`), go to it.
    pub fn base(&self) -> &Arc<dyn IosDeviceServices> {
        &self.base
    }

    /// The generation's services under `services`, or `services` itself when it is not a shared
    /// reader.
    pub fn base_of(services: &Arc<dyn IosDeviceServices>) -> Arc<dyn IosDeviceServices> {
        capability_of::<dyn UnderSharedReads, _>(services).map_or_else(|| services.clone(), |reads| reads.under())
    }

    /// Signals when a foreground reading lists a different set of application processes than the one
    /// before it.
    pub fn application_process_changes(&self) -> EventStream<()> {
        self.application_process_signal.subscribe()
    }

    /// Ends every subscriber of `application_process_changes` (the generation went away).
    pub fn finish(&self) {
        self.application_process_signal.finish();
    }

    /// How many readings of each kind reached the device in this generation.
    pub fn read_count(&self, kind: IosDeviceReadKind) -> u64 {
        lock(&self.counts).get(&kind).copied().unwrap_or(0)
    }

    /// The table as the device has it after Trail's last change: a reading that Trail changed the
    /// device under shows it before the change, so it is made again.
    async fn shared<V, F>(
        &self,
        kind: IosDeviceReadKind,
        flight: &IosDeviceSingleFlight<Vec<V>>,
        read: impl Fn() -> F + Send + Sync,
    ) -> Result<Vec<V>, IosDeviceServiceFailure>
    where
        V: Clone + Send + Sync + 'static,
        F: Future<Output = Result<Vec<V>, IosDeviceServiceFailure>> + Send + 'static,
    {
        loop {
            let epoch = self.change_epoch.load(Ordering::SeqCst);
            let value = self.read_in(epoch, kind, flight, read()).await?;
            if self.change_epoch.load(Ordering::SeqCst) == epoch {
                return Ok(value);
            }
            LOG.debug(
                "device table read again: Trail changed the device meanwhile",
                &[("device", LogValue::id(&self.udid)), ("kind", LogValue::public(kind.log_text()))],
            );
        }
    }

    async fn read_in<V, F>(
        &self,
        epoch: u64,
        kind: IosDeviceReadKind,
        flight: &IosDeviceSingleFlight<Vec<V>>,
        read: F,
    ) -> Result<Vec<V>, IosDeviceServiceFailure>
    where
        V: Clone + Send + Sync + 'static,
        F: Future<Output = Result<Vec<V>, IosDeviceServiceFailure>> + Send + 'static,
    {
        let udid = self.udid.clone();
        let counts = self.counts.clone();
        let (value, _) = flight
            .run(epoch, async move {
                let started = Instant::now();
                let outcome = read.await;
                let total = {
                    let mut counts = lock(&counts);
                    let count = counts.entry(kind).or_insert(0);
                    *count = count.wrapping_add(1);
                    *count
                };
                let milliseconds = started.elapsed().as_millis() as u64;
                match &outcome {
                    Ok(value) => LOG.debug(
                        "device table read",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("kind", LogValue::public(kind.log_text())),
                            ("ms", LogValue::public(milliseconds)),
                            ("items", LogValue::public(value.len())),
                            ("reads", LogValue::public(total)),
                        ],
                    ),
                    Err(error) => LOG.debug(
                        "device table read failed",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("kind", LogValue::public(kind.log_text())),
                            ("ms", LogValue::public(milliseconds)),
                            ("error.type", LogValue::error_type(error)),
                            ("error", LogValue::error(error)),
                        ],
                    ),
                }
                outcome
            })
            .await?;
        Ok(value)
    }

    /// Marks a change to the device when the returned value drops, however the call ends.
    fn changing(&self) -> OnDrop<impl FnOnce() + '_> {
        OnDrop::new(move || {
            self.change_epoch.fetch_add(1, Ordering::SeqCst);
        })
    }

    fn note_application_processes(&self, list: &[IosDeviceForegroundProcess]) {
        let pids: HashSet<u32> =
            list.iter().filter(|process| process.is_application).map(|process| process.pid).collect();
        let changed = {
            let mut last = lock(&self.last_application_pids);
            let changed = last.as_ref().is_some_and(|previous| *previous != pids);
            *last = Some(pids);
            changed
        };
        if changed {
            self.application_process_signal.signal();
        }
    }
}

#[async_trait]
impl IosDeviceServices for IosDeviceSharedReads {
    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        self.shared(IosDeviceReadKind::Processes, &self.processes, || {
            let base = self.base.clone();
            async move { base.running_processes().await }
        })
        .await
    }

    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        let list = self
            .shared(IosDeviceReadKind::ForegroundProcesses, &self.foreground, || {
                let base = self.base.clone();
                async move { base.foreground_processes().await }
            })
            .await?;
        self.note_application_processes(&list);
        Ok(list)
    }

    async fn installed_apps(
        &self,
        include_hidden: bool,
    ) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        let (kind, flight) = if include_hidden {
            (IosDeviceReadKind::InstalledAppsWithHidden, &self.installed_with_hidden)
        } else {
            (IosDeviceReadKind::InstalledApps, &self.installed)
        };
        self.shared(kind, flight, || {
            let base = self.base.clone();
            async move { base.installed_apps(include_hidden).await }
        })
        .await
    }

    async fn launch_app(
        &self,
        bundle_identifier: &str,
        arguments: &[String],
        environment: &HashMap<String, String>,
        terminate_existing: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        let _changed = self.changing();
        self.base.launch_app(bundle_identifier, arguments, environment, terminate_existing).await
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        let _changed = self.changing();
        self.base.signal_process(pid, signal).await
    }

    async fn uninstall_app(&self, bundle_identifier: &str) -> Result<(), IosDeviceServiceFailure> {
        let _changed = self.changing();
        self.base.uninstall_app(bundle_identifier).await
    }

    async fn install_app(&self, url: &Path) -> Result<(), IosDeviceServiceFailure> {
        let _changed = self.changing();
        self.base.install_app(url).await
    }

    async fn app_details(&self, bundle_identifier: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        self.base.app_details(bundle_identifier).await
    }

    async fn app_icon(&self, bundle_identifier: &str, side: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        self.base.app_icon(bundle_identifier, side).await
    }

    async fn list_files(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
    ) -> Result<Vec<String>, IosDeviceServiceFailure> {
        self.base.list_files(domain, path).await
    }

    async fn pull_file(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        self.base.pull_file(domain, path, destination).await
    }

    async fn open_termination_monitor(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.base.open_termination_monitor(pid, events).await
    }

    async fn open_notifications(
        &self,
        names: &[String],
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.base.open_notifications(names, events).await
    }

    async fn open_regional_watch(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.base.open_regional_watch(events).await
    }
}
