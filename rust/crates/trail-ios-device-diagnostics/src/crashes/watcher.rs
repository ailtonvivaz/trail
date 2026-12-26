//! Watches one physical device for crashes. Reads only; controls nothing on the device. Nothing here
//! polls: every reading of the device is the answer to an event.
//!
//! - Exit: one process-termination channel per watched app process: only the app under test and the
//!   apps Trail opened, at most `maximum_monitored_processes`, pushed once when the process ends. Any
//!   other app process is tracked by the re-readings, and its exit (seen as a gap in the list) still
//!   looks for the report. The status rides on the exit (terminating signal, core dump);
//!   `SIGKILL`/`SIGTERM` with no report stays a plain exit. What Trail asked for
//!   (`IosDeviceExpectedExits`) is never evidence.
//! - Entry: a launch or activation of Trail hands its pid straight over: tracked and watched with no
//!   reading. Otherwise a new process shows up only in a re-reading of the process list, done on
//!   events: the start, a URL or a launch with no pid, a change of the application processes the
//!   foreground reading saw, the end of any watched process, `refresh` for lock/unlock cues, and
//!   inventory changes (which reload the installed apps first). Input alone never re-reads. Events
//!   within `discovery_debounce` share one reading, and two re-readings are at least
//!   `minimum_rescan_interval` apart (the trailing one waits). A new process is `ProcessStarted`, so
//!   a relaunched app stops answering with the crash it had.
//! - Report: see `reports.rs`.
//!
//! A channel that drops while the tunnel lives is reopened once; if that fails, or it drops again,
//! it is logged and the process stays tracked without a monitor. The watcher never retires itself
//! for a channel: the Session's own power watch ends the generation.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use futures_util::future::BoxFuture;
use tokio_util::sync::CancellationToken;
use trail_application::InstalledApplication;
use trail_base::{Buffering, EventSender, EventStream, TrailResult, event_stream};
use trail_diagnostics::{CrashEvidence, CrashProcessExit, CrashProcessStart, CrashSource, CrashSourceKind};
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceExpectedExits, IosDeviceProcessStart,
    IosDeviceProcessTermination, IosDeviceServiceFailure, IosDeviceServices,
};
use trail_logging::LogValue;

use crate::{IosDeviceCrashConfiguration, IosDeviceDiagnosticsClock, IosDeviceToolsLog};

/// The Session's selected application (the app under test), read locally.
pub type IosDeviceSelectedApplication = Arc<dyn Fn() -> BoxFuture<'static, Option<String>> + Send + Sync>;

/// The wait between events; dropping the future cancels it.
pub type IosDeviceCrashPause = Arc<dyn Fn(Duration) -> BoxFuture<'static, ()> + Send + Sync>;

/// What the watcher is built from. The signals are optional: without one, that cue never comes.
pub struct IosDeviceCrashWatch {
    pub udid: String,
    pub services: Arc<dyn IosDeviceServices>,
    pub expected_exits: Arc<IosDeviceExpectedExits>,
    pub applications: Vec<InstalledApplication>,
    pub configuration: IosDeviceCrashConfiguration,
    pub events: EventSender<TrailResult<CrashEvidence>>,
    pub process_starts: Option<EventStream<IosDeviceProcessStart>>,
    pub application_changes: Option<EventStream<()>>,
    pub selection_changes: Option<EventStream<()>>,
    pub refresh_cues: Option<EventStream<()>>,
    pub inventory_changes: Option<EventStream<()>>,
    pub selected_application: IosDeviceSelectedApplication,
    pub now: IosDeviceDiagnosticsClock,
    pub pause: IosDeviceCrashPause,
}

impl IosDeviceCrashWatch {
    /// A watch with no signal, no selected application, the system clock and real waits.
    pub fn new(
        udid: impl Into<String>,
        services: Arc<dyn IosDeviceServices>,
        configuration: IosDeviceCrashConfiguration,
        events: EventSender<TrailResult<CrashEvidence>>,
    ) -> Self {
        Self {
            udid: udid.into(),
            services,
            expected_exits: Arc::new(IosDeviceExpectedExits::default()),
            applications: Vec::new(),
            configuration,
            events,
            process_starts: None,
            application_changes: None,
            selection_changes: None,
            refresh_cues: None,
            inventory_changes: None,
            selected_application: Arc::new(|| Box::pin(async { None })),
            now: Arc::new(SystemTime::now),
            pause: Arc::new(|duration| Box::pin(tokio::time::sleep(duration))),
        }
    }
}

struct Signals {
    process_starts: Option<EventStream<IosDeviceProcessStart>>,
    application_changes: Option<EventStream<()>>,
    selection_changes: Option<EventStream<()>>,
    refresh_cues: Option<EventStream<()>>,
    inventory_changes: Option<EventStream<()>>,
    channel_events: EventStream<ChannelEvent>,
}

#[derive(Debug, Clone)]
pub(super) struct Tracked {
    pub(super) application_id: String,
    pub(super) process_name: String,
    /// First seen in a re-reading that Trail's own action caused: watched before the others.
    pub(super) opened_by_trail: bool,
    /// When the watch first saw it; `None` when it ran before the watch.
    pub(super) started_at: Option<SystemTime>,
}

pub(super) struct Monitor {
    pub(super) token: u64,
    pub(super) channel: Option<Arc<dyn IosDeviceChannel>>,
    pub(super) reopened: bool,
}

pub(super) struct ChannelEvent {
    pub(super) pid: u32,
    pub(super) token: u64,
    pub(super) event: IosDeviceChannelEvent,
}

/// What the events change. Locked for one step at a time, never across a wait.
#[derive(Default)]
pub(super) struct State {
    pub(super) applications: Vec<InstalledApplication>,
    pub(super) tracked: BTreeMap<u32, Tracked>,
    pub(super) monitors: HashMap<u32, Monitor>,
    /// Pids whose termination was reported but that a re-reading may still list for a moment.
    pub(super) terminated: HashSet<u32>,
    /// Pids whose channel could not be (re)opened: tracked, never monitored again; the re-reading
    /// diff covers them.
    pub(super) unmonitorable: HashSet<u32>,
    pub(super) next_token: u64,
    pub(super) baseline_read: bool,
    pub(super) scanning: bool,
    pub(super) rescan_needed: bool,
    pub(super) application_refresh_needed: bool,
    pub(super) activity_since_last_read: bool,
    /// When the last re-reading of the process list finished: the next waits until
    /// `minimum_rescan_interval` after it.
    pub(super) last_read_at: Option<SystemTime>,
    pub(super) seen_reports: HashSet<String>,
    refresh_pending: bool,
    pub(super) stopped: bool,
}

impl State {
    pub(super) fn rank(&self, pid: u32, under_test: Option<&str>) -> (bool, bool, u32) {
        match self.tracked.get(&pid) {
            Some(process) => (under_test == Some(process.application_id.as_str()), process.opened_by_trail, pid),
            None => (false, false, pid),
        }
    }
}

pub struct IosDeviceCrashWatcher {
    pub(super) udid: String,
    pub(super) services: Arc<dyn IosDeviceServices>,
    expected_exits: Arc<IosDeviceExpectedExits>,
    pub(super) configuration: IosDeviceCrashConfiguration,
    pub(super) events: EventSender<TrailResult<CrashEvidence>>,
    selected_application: IosDeviceSelectedApplication,
    pub(super) now: IosDeviceDiagnosticsClock,
    pause: IosDeviceCrashPause,
    pub(super) channel_sink: EventSender<ChannelEvent>,
    signals: Mutex<Option<Signals>>,
    pub(super) stop: CancellationToken,
    runtime: tokio::runtime::Handle,
    state: Mutex<State>,
}

/// Resets the scanning flag when a reading ends early (an error, or a caller that stops waiting).
pub(super) struct Scanning<'a>(pub(super) Option<&'a IosDeviceCrashWatcher>);

impl Drop for Scanning<'_> {
    fn drop(&mut self) {
        if let Some(watcher) = self.0 {
            watcher.state().scanning = false;
        }
    }
}

impl IosDeviceCrashWatcher {
    /// Where a physical device installs user apps (lowercase, unlike the Simulator's
    /// `data/Containers`); system apps live elsewhere and are skipped.
    pub const USER_APPLICATION_MARKER: &'static str = "/containers/bundle/application/";

    /// Must be called inside a Tokio runtime.
    pub fn new(watch: IosDeviceCrashWatch) -> Arc<Self> {
        let (channel_sink, channel_events) = event_stream(Buffering::Unbounded);
        Arc::new(Self {
            udid: watch.udid,
            services: watch.services,
            expected_exits: watch.expected_exits,
            configuration: watch.configuration,
            events: watch.events,
            selected_application: watch.selected_application,
            now: watch.now,
            pause: watch.pause,
            channel_sink,
            signals: Mutex::new(Some(Signals {
                process_starts: watch.process_starts,
                application_changes: watch.application_changes,
                selection_changes: watch.selection_changes,
                refresh_cues: watch.refresh_cues,
                inventory_changes: watch.inventory_changes,
                channel_events,
            })),
            stop: CancellationToken::new(),
            runtime: tokio::runtime::Handle::current(),
            state: Mutex::new(State { applications: watch.applications, ..State::default() }),
        })
    }

    pub(super) fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Reads the starting state (processes and report names already there are history, never live),
    /// opens the monitors and starts listening for events.
    pub async fn start(self: &Arc<Self>) -> Result<(), IosDeviceServiceFailure> {
        let signals = self.signals.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(signals) = signals {
            if let Some(stream) = signals.process_starts {
                self.listen(stream, |watcher, start| async move { watcher.process_started(start).await });
            }
            if let Some(stream) = signals.application_changes {
                self.listen(stream, |watcher, ()| async move { watcher.refresh() });
            }
            if let Some(stream) = signals.selection_changes {
                self.listen(stream, |watcher, ()| async move { watcher.selection_changed().await });
            }
            if let Some(stream) = signals.refresh_cues {
                self.listen(stream, |watcher, ()| async move { watcher.refresh() });
            }
            if let Some(stream) = signals.inventory_changes {
                self.listen(stream, |watcher, ()| async move { watcher.inventory_changed() });
            }
            self.listen(signals.channel_events, |watcher, event| async move { watcher.handle(event).await });
        }
        self.scan().await?;
        let names = self.report_names().await?;
        self.state().seen_reports = names.into_iter().collect();
        Ok(())
    }

    /// One task per signal; it holds the watcher only while it handles an event.
    fn listen<T, F, Fut>(self: &Arc<Self>, mut stream: EventStream<T>, handle: F)
    where
        T: Send + 'static,
        F: Fn(Arc<Self>, T) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let watcher: Weak<Self> = Arc::downgrade(self);
        let stop = self.stop.clone();
        self.runtime.spawn(async move {
            loop {
                let event = tokio::select! {
                    biased;
                    () = stop.cancelled() => None,
                    event = stream.next() => event,
                };
                let (Some(event), Some(watcher)) = (event, watcher.upgrade()) else {
                    break;
                };
                handle(watcher, event).await;
            }
        });
    }

    /// A cue that a process may be new (the device was locked or unlocked): one coalesced re-reading
    /// of the process list.
    pub fn refresh(self: &Arc<Self>) {
        self.request_refresh();
    }

    /// A cue that installed apps changed (install, update, uninstall): reload the known app list
    /// before re-reading processes so newly installed or re-signed bundles match.
    fn inventory_changed(self: &Arc<Self>) {
        self.state().application_refresh_needed = true;
        self.request_refresh();
    }

    /// Cancels the listeners, closes every channel and ends the evidence stream. Idempotent.
    pub fn stop(&self) {
        let channels = {
            let mut state = self.state();
            if state.stopped {
                return;
            }
            state.stopped = true;
            state.monitors.drain().filter_map(|(_, monitor)| monitor.channel).collect()
        };
        self.stop.cancel();
        self.channel_sink.finish();
        self.close(channels);
        self.events.finish();
    }

    pub(super) fn close(&self, channels: Vec<Arc<dyn IosDeviceChannel>>) {
        if channels.is_empty() {
            return;
        }
        let udid = self.udid.clone();
        self.runtime.spawn(async move {
            for channel in channels {
                if let Err(error) = channel.close().await {
                    IosDeviceToolsLog::CRASHES.debug(
                        "termination channel close failed",
                        &[("device", LogValue::id(&udid)), ("error", LogValue::error(&error))],
                    );
                }
            }
        });
    }

    pub(super) async fn under_test(&self) -> Option<String> {
        (self.selected_application)().await
    }

    /// Trail launched, activated or opened a URL. A launch with its pid is tracked and watched right
    /// away, with no reading of the process list; without one (a URL, a device that gave no pid) the
    /// list is read again.
    async fn process_started(self: &Arc<Self>, start: IosDeviceProcessStart) {
        let launched = {
            let state = self.state();
            if state.stopped {
                return;
            }
            start.pid.filter(|pid| *pid != 0).zip(start.application_id.as_deref()).and_then(|(pid, id)| {
                state
                    .applications
                    .iter()
                    .find(|app| app.application_id == id && Self::is_user_application(app))
                    .map(|app| (pid, app.clone()))
            })
        };
        let Some((pid, application)) = launched else {
            self.state().activity_since_last_read = true;
            self.request_refresh();
            return;
        };
        {
            let mut state = self.state();
            if state.tracked.contains_key(&pid) {
                return;
            }
            let at = (self.now)();
            state.terminated.remove(&pid);
            state.unmonitorable.remove(&pid);
            let process = Tracked {
                application_id: application.application_id,
                process_name: start.executable.as_deref().and_then(Self::process_name).unwrap_or(application.name),
                opened_by_trail: true,
                started_at: Some(at),
            };
            if state.baseline_read {
                self.events.send(Ok(Self::started(pid, &process, at)));
            }
            state.tracked.insert(pid, process);
        }
        let under_test = self.under_test().await;
        self.fill_monitors(under_test).await;
        let monitored = self.state().monitors.len();
        IosDeviceToolsLog::CRASHES.debug(
            "crash watch took a launched pid",
            &[
                ("device", LogValue::id(&self.udid)),
                ("pid", LogValue::public(i64::from(pid))),
                ("monitored", LogValue::public(monitored)),
            ],
        );
    }

    pub(super) fn started(pid: u32, process: &Tracked, at: SystemTime) -> CrashEvidence {
        CrashEvidence::ProcessStarted(CrashProcessStart::new(
            pid.cast_signed(),
            Some(process.application_id.clone()),
            process.process_name.clone(),
            at,
        ))
    }

    /// The app under test changed: a process of it that is already tracked gets a monitor now, with
    /// no reading.
    async fn selection_changed(self: &Arc<Self>) {
        {
            let state = self.state();
            if state.stopped || !state.baseline_read {
                return;
            }
        }
        let under_test = self.under_test().await;
        self.fill_monitors(under_test).await;
    }

    /// Coalesces the cues of the next `discovery_debounce` into one reading, held until
    /// `minimum_rescan_interval` after the last one. Never re-arms by itself.
    pub(super) fn request_refresh(self: &Arc<Self>) {
        {
            let mut state = self.state();
            if state.stopped || state.refresh_pending {
                return;
            }
            state.refresh_pending = true;
        }
        let watcher = Arc::downgrade(self);
        let stop = self.stop.clone();
        let pause = self.pause.clone();
        let debounce = self.configuration.discovery_debounce;
        self.runtime.spawn(async move {
            let waited = async {
                pause(debounce).await;
                let quiet = watcher.upgrade().and_then(|watcher| watcher.remaining_quiet());
                if let Some(quiet) = quiet {
                    pause(quiet).await;
                }
            };
            tokio::select! {
                biased;
                () = stop.cancelled() => return,
                () = waited => {}
            }
            if let Some(watcher) = watcher.upgrade() {
                watcher.run_refresh().await;
            }
        });
    }

    /// How long until a re-reading is allowed again, in whole milliseconds rounded up; `None` when
    /// it is now.
    fn remaining_quiet(&self) -> Option<Duration> {
        let last_read_at = self.state().last_read_at?;
        let elapsed = (self.now)().duration_since(last_read_at).ok()?;
        let remaining = self.configuration.minimum_rescan_interval.checked_sub(elapsed)?;
        if remaining.is_zero() {
            return None;
        }
        let milliseconds = remaining.as_nanos().div_ceil(1_000_000);
        Some(Duration::from_millis(u64::try_from(milliseconds).unwrap_or(u64::MAX)))
    }

    async fn run_refresh(self: &Arc<Self>) {
        {
            let mut state = self.state();
            state.refresh_pending = false;
            if state.stopped {
                return;
            }
        }
        if let Err(error) = self.scan().await {
            IosDeviceToolsLog::CRASHES.debug(
                "process re-reading failed",
                &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
            );
        }
    }

    pub(super) fn exited(
        self: &Arc<Self>,
        pid: u32,
        process: Tracked,
        at: SystemTime,
        how: Option<&IosDeviceProcessTermination>,
    ) {
        if self.expected_exits.covers(&process.application_id, process.started_at, at) {
            return;
        }
        let source = CrashSource::new(
            CrashSourceKind::ProcessExit,
            Some(pid.to_string()),
            None,
            how.and_then(Self::description),
            at,
            None,
        );
        self.events.send(Ok(CrashEvidence::ProcessExited(CrashProcessExit::new(
            pid.cast_signed(),
            Some(process.application_id.clone()),
            process.process_name.clone(),
            at,
            source,
            how.and_then(|how| how.terminating_signal),
            how.and_then(|how| how.was_core_dump_created),
        ))));
        let watcher = Arc::downgrade(self);
        let stop = self.stop.clone();
        let pause = self.pause.clone();
        let delays = self.configuration.report_read_delays.clone();
        self.runtime.spawn(Self::read_reports(watcher, stop, pause, delays, process, pid));
    }
}
