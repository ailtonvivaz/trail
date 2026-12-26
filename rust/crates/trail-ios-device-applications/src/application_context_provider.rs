//! The application in front on a physical iPhone, from the device's own process list.
//!
//! The device pushes no foreground event, so `observe` reads the instruments `deviceinfo` process
//! list (`foregroundRunning`, ~0.7 s for ~600 processes) and yields only a change. The cadence
//! follows what happens: while a client watches the context (`ApplicationContextDemand`) it is read
//! every `poll_interval` (2 s), so a change made on the phone shows at once. Unwatched, the delay
//! doubles while nothing changes up to `maximum_poll_interval` (30 s), and an action of Trail or a
//! lock change brings it back to 2 s: what Trail caused is seen as fast as when watched, and a phone
//! nobody looks at is read twice a minute. Readings go through the generation's shared reader
//! (`IosDeviceSharedReads`), so a heartbeat, a launch's confirmation or the accessibility pid lookup
//! that asks at the same time shares the reading. System UI services (the keyboard, the
//! accessibility UI server) report the flag too, so the foreground application is an application
//! process with the flag whose executable lives in the bundle of a Home Screen app (the non-hidden
//! installed list). With none, the Home Screen is in front (SpringBoard, as the Simulator reports
//! it).
//!
//! The installed list (path to bundle identifier) is cached and read again only when a foreground
//! application process shows up that the cache does not explain; a process that still does not
//! match after the read (a system service) is remembered by pid so it does not cost a read per
//! poll.

use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_application::{ApplicationContextDemand, ApplicationContextObservationStream};
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, EventStream, OwnedTask, RetryBackoff, SharedClock, TrailError,
    TrailResult, event_stream,
};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceForegroundProcess,
    IosDeviceInstalledApp, IosDeviceServiceFailure, IosDeviceServices,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ApplicationContextFields, ApplicationContextObservation, ApplicationRunState, ApplicationSurface};

use crate::application_mapper::IosDeviceApplicationMapper;
use crate::wake_latch::IosDeviceWakeLatch;

static LOG: Logger = Logger::new(Area::Ios, "device-application-context");

pub type IosDeviceWakeUps = Arc<dyn Fn() -> Vec<EventStream<()>> + Send + Sync>;

/// What the device shows: the applications in front (the focused one first), none = Home; and every
/// Home Screen app with a live process, in front or not (the list is the whole process table, so an
/// app missing from it does not run: an app killed from the App Switcher reads not running, not
/// background).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Reading {
    pub(crate) foreground: Vec<String>,
    pub(crate) running: BTreeSet<String>,
}

/// The foreground and the running applications among `processes`, with `unexplained` the
/// application processes no app in `apps` owns.
pub(crate) fn resolve(processes: &[IosDeviceForegroundProcess], apps: &[IosDeviceInstalledApp]) -> (Reading, Vec<u32>) {
    let mut reading = Reading { foreground: Vec::new(), running: BTreeSet::new() };
    let mut unexplained = Vec::new();
    for process in processes.iter().filter(|process| process.is_application) {
        let owner = apps.iter().find(|app| {
            !app.is_hidden && IosDeviceApplicationMapper::is_process(Some(&process.real_app_name), &app.path)
        });
        let Some(owner) = owner else {
            unexplained.push(process.pid);
            continue;
        };
        reading.running.insert(owner.bundle_identifier.clone());
        if process.foreground_running == Some(true) && !reading.foreground.contains(&owner.bundle_identifier) {
            reading.foreground.push(owner.bundle_identifier.clone());
        }
    }
    (reading, unexplained)
}

pub struct IosDeviceApplicationContextProviderOptions {
    pub clock: SharedClock,
    pub generation: u64,
    pub poll_interval: Duration,
    pub maximum_poll_interval: Duration,
    pub generation_alive: Arc<dyn Fn() -> bool + Send + Sync>,
    /// Signals that the device may show something else (an action of Trail, a lock change).
    pub wake_ups: IosDeviceWakeUps,
}

impl Default for IosDeviceApplicationContextProviderOptions {
    fn default() -> Self {
        Self {
            clock: ContinuousRuntimeClock::shared(),
            generation: 1,
            poll_interval: IosDeviceApplicationContextProvider::DEFAULT_POLL_INTERVAL,
            maximum_poll_interval: IosDeviceApplicationContextProvider::DEFAULT_MAXIMUM_POLL_INTERVAL,
            generation_alive: Arc::new(|| true),
            wake_ups: Arc::new(Vec::new),
        }
    }
}

#[derive(Default)]
struct State {
    sequence: u64,
    demand: Option<Arc<ApplicationContextDemand>>,
    installed: Option<Vec<IosDeviceInstalledApp>>,
    /// Foreground application processes a fresh installed list did not explain.
    unmatched_pids: HashSet<u32>,
}

pub struct IosDeviceApplicationContextProvider {
    services: Arc<dyn IosDeviceServices>,
    device_id: DeviceId,
    udid: String,
    options: IosDeviceApplicationContextProviderOptions,
    state: Mutex<State>,
}

impl IosDeviceApplicationContextProvider {
    pub const SPRING_BOARD_BUNDLE_IDENTIFIER: &'static str = "com.apple.springboard";
    pub const DEFAULT_POLL_INTERVAL: Duration = Duration::from_secs(2);
    pub const DEFAULT_MAXIMUM_POLL_INTERVAL: Duration = Duration::from_secs(30);

    pub fn new(
        services: Arc<dyn IosDeviceServices>,
        device_id: DeviceId,
        udid: impl Into<String>,
        mut options: IosDeviceApplicationContextProviderOptions,
    ) -> Self {
        options.maximum_poll_interval = options.poll_interval.max(options.maximum_poll_interval);
        Self { services, device_id, udid: udid.into(), options, state: Mutex::default() }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        // Every update is complete before the lock is released.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn use_demand(&self, demand: Arc<ApplicationContextDemand>) {
        self.state().demand = Some(demand);
    }

    fn is_watched(&self) -> bool {
        self.state().demand.as_ref().is_some_and(|demand| demand.is_watched())
    }

    pub async fn reconcile(&self) -> TrailResult<ApplicationContextObservation> {
        let reading = self.read().await?;
        self.next_observation(&reading)
    }

    /// The first reading, then every change, until the stream is dropped or a read fails. Must run
    /// inside a Tokio runtime.
    pub fn observe(self: &Arc<Self>) -> ApplicationContextObservationStream {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let mut wake_ups = (self.options.wake_ups)();
        if let Some(demand) = &self.state().demand {
            wake_ups.push(demand.changes());
        }
        let provider = Arc::downgrade(self);
        let udid = self.udid.clone();
        let clock = Arc::clone(&self.options.clock);
        let poll_interval = self.options.poll_interval;
        let initial = nanoseconds(poll_interval);
        let ceiling = nanoseconds(self.options.maximum_poll_interval);
        let output = sender.clone();
        let task = OwnedTask::spawn(async move {
            let latch = Arc::new(IosDeviceWakeLatch::default());
            let _forwarders: Vec<OwnedTask<()>> = wake_ups
                .into_iter()
                .map(|mut signals| {
                    let latch = Arc::clone(&latch);
                    OwnedTask::spawn(async move {
                        while signals.next().await.is_some() {
                            latch.signal();
                        }
                    })
                })
                .collect();
            let mut backoff = RetryBackoff::new(initial, ceiling, 0.0);
            let mut last: Option<Reading> = None;
            while let Some(provider) = provider.upgrade() {
                let observation = match provider.read().await {
                    Ok(reading) if last.as_ref() == Some(&reading) => Ok(None),
                    Ok(reading) => {
                        backoff.reset();
                        let observation = provider.next_observation(&reading).map(Some);
                        last = Some(reading);
                        observation
                    }
                    Err(error) => Err(error),
                };
                match observation {
                    Ok(Some(observation)) => {
                        output.send(Ok(observation));
                    }
                    Ok(None) => {}
                    Err(error) => {
                        LOG.debug(
                            "physical device foreground poll ended",
                            &[("device", LogValue::id(&udid)), ("error", LogValue::error(&error))],
                        );
                        output.send(Err(error));
                        break;
                    }
                }
                if provider.is_watched() {
                    backoff.reset();
                }
                drop(provider);
                let delay = backoff.next_delay_with(0.0);
                if latch.wait(delay, clock.as_ref()).await {
                    // Trail acted or the lock changed: read soon, at the shortest cadence.
                    backoff.reset();
                    clock.sleep_for(poll_interval).await;
                    backoff.next_delay_with(0.0);
                }
            }
            output.finish();
        });
        // The task lives as long as someone reads the stream.
        sender.on_termination(move |_| drop(task));
        stream
    }

    async fn read(&self) -> TrailResult<Reading> {
        let processes = self.services.foreground_processes().await.map_err(|failure| self.contained(failure))?;
        let (mut reading, unexplained) = {
            let mut state = self.state();
            let live: HashSet<u32> = processes.iter().map(|process| process.pid).collect();
            state.unmatched_pids.retain(|pid| live.contains(pid));
            resolve(&processes, state.installed.as_deref().unwrap_or_default())
        };
        let unknown = {
            let state = self.state();
            unexplained.iter().any(|pid| !state.unmatched_pids.contains(pid))
        };
        if unknown {
            let apps = self.services.installed_apps(false).await.map_err(|failure| self.contained(failure))?;
            let (resolved, unexplained) = resolve(&processes, &apps);
            let mut state = self.state();
            state.installed = Some(apps);
            state.unmatched_pids.extend(unexplained);
            reading = resolved;
        }
        Ok(reading)
    }

    fn next_observation(&self, reading: &Reading) -> TrailResult<ApplicationContextObservation> {
        let sequence = {
            let mut state = self.state();
            state.sequence = state.sequence.wrapping_add(1);
            state.sequence
        };
        let surface = reading
            .foreground
            .first()
            .map_or(ApplicationSurface::Home, |id| ApplicationSurface::Application(id.clone()));
        ApplicationContextObservation::new(ApplicationContextFields {
            surface,
            visible_application_ids: Some(reading.foreground.clone()),
            evidence: None,
            run_state: Some(ApplicationRunState::new(reading.running.clone(), BTreeSet::new(), true)),
            home_application_id: Some(Self::SPRING_BOARD_BUNDLE_IDENTIFIER.to_owned()),
            generation: self.options.generation,
            sequence,
            observed_at_monotonic_nanoseconds: self.options.clock.now(),
        })
    }

    fn contained(&self, failure: IosDeviceServiceFailure) -> TrailError {
        LOG.debug(
            "physical device foreground read failed",
            &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&failure))],
        );
        IosDeviceFailureContainment::trail_error(
            &failure,
            IosDeviceCallKind::Read,
            &self.device_id,
            (self.options.generation_alive)(),
            IosDeviceFailureContext::Other,
            PhysicalDeviceDiagnostic::OsVersionUnsupported,
            &[],
            None,
        )
    }
}

fn nanoseconds(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}
