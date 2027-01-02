//! Watches one booted Simulator for crashes. It only reads: it controls nothing.
//!
//! - Death: kernel process events (`EVFILT_PROC NOTE_EXIT`) on the host pid of each user-app
//!   process. The pid `simctl launch` prints is the host pid.
//! - New processes: a fork event on `launchd_sim` triggers a read of what it started since.
//! - Message: one `log stream` narrowed to the crash lines the user's apps write about themselves.
//! - Report: a write event on the DiagnosticReports folders; a new `.ips` of this device is read
//!   when it lands, 2 to 16 s after the death.

use std::collections::{HashMap, HashSet};
use std::fs::{File, OpenOptions};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use tokio::io::unix::AsyncFd;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use trail_application::InstalledApplication;
use trail_base::{EventSender, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    CrashDiscovery, CrashEvidence, CrashProcessExit, CrashProcessStart, CrashSource, CrashSourceKind,
};
use trail_ios_profile::LaunchdSimProcessSampler;
use trail_ios_toolchain::read_property_list;
use trail_logging::LogValue;

use super::started_processes::{StartedProcess, StartedProcesses};
use super::{IosDiagnosticReportsScanner, LOG};
use crate::native::{self, KernelEvent, KernelQueue};

/// In the executable path of every app a person installed; a system app is in the runtime.
const USER_APPLICATION_MARKER: &str = "/data/Containers/Bundle/Application/";
const RESCAN_COALESCE: Duration = Duration::from_millis(250);
/// How long an app exit waits to tell a crash from the whole Simulator stopping.
const SHUTDOWN_SETTLE: Duration = Duration::from_millis(300);
const REPORT_RETRY_DELAY: Duration = Duration::from_secs(1);
const REPORT_MAXIMUM_ATTEMPTS: u32 = 8;

/// The crash lines of the user's apps alone: a system process dying in a Swift trap (`PosterBoard`
/// does) would become a crash with no app, which concerns any action. The path comes first, which
/// spares the Simulator from searching the text of every other process's messages.
pub(super) fn crash_log_predicate() -> String {
    format!(
        "processImagePath CONTAINS \"{USER_APPLICATION_MARKER}\" AND (\
         eventMessage CONTAINS \"Fatal error: \" OR \
         eventMessage CONTAINS \"Precondition failed: \" OR \
         eventMessage CONTAINS \"Assertion failed: \" OR \
         eventMessage BEGINSWITH \"*** Terminating app due to uncaught exception\" OR \
         eventMessage CONTAINS \"RCTFatal\" OR \
         eventMessage CONTAINS \"Unhandled JS Exception\")"
    )
}

/// `CFBundleIdentifier` of the `.app` that holds `executable_path` (`…/X.app/X`), read from the
/// host's copy of the Simulator's file system; `None` when there is no readable Info.plist.
pub fn bundle_identifier(executable_path: &str) -> Option<String> {
    let end = executable_path.rfind(".app/")?;
    let info = Path::new(&format!("{}.app", &executable_path[..end])).join("Info.plist");
    let Some(dictionary) = read_property_list(&info) else {
        LOG.debug("App bundle identifier unreadable", &[("path", LogValue::private(info.display()))]);
        return None;
    };
    dictionary
        .get("CFBundleIdentifier")
        .and_then(plist::Value::as_string)
        .filter(|identifier| !identifier.is_empty())
        .map(str::to_owned)
}

async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    match tokio::task::spawn_blocking(work).await {
        Ok(value) => Some(value),
        Err(error) => {
            LOG.debug("A crash watcher read failed", &[("cause", LogValue::error(&error))]);
            None
        }
    }
}

enum Timer {
    Rescan,
    /// An app exit, published unless the Simulator went away with it.
    Settle(CrashProcessExit),
    RetryReport {
        name: String,
        file: PathBuf,
    },
}

struct WatchedProcess {
    application_id: Option<String>,
    name: String,
}

pub(super) struct CrashWatcher {
    udid: String,
    applications: Vec<InstalledApplication>,
    scanner: IosDiagnosticReportsScanner,
    output: EventSender<TrailResult<CrashEvidence>>,
    root: i32,
    started: StartedProcesses,
    watched: HashMap<i32, WatchedProcess>,
    /// Open while their events are watched.
    folders: Vec<File>,
    seen_reports: HashSet<String>,
    report_attempts: HashMap<String, u32>,
    timers: Vec<(Instant, Timer)>,
}

fn kernel_failure(error: &std::io::Error) -> TrailError {
    LOG.debug("Could not watch the Simulator's processes", &[("cause", LogValue::error(error))]);
    TrailError::new(TrailErrorCode::Internal, "The host could not watch the Simulator for crashes.")
}

fn not_booted(udid: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::DeviceNotReady,
        "The iOS Simulator is not booted; there is nothing to watch for crashes.",
    )
    .detail("udid", udid)
}

pub(super) struct ArmedWatcher {
    watcher: CrashWatcher,
    queue: AsyncFd<KernelQueue>,
}

impl ArmedWatcher {
    /// Delivers events until `stop`, or until the Simulator stops, which also raises `stop`.
    pub(super) async fn run(mut self, stop: CancellationToken) {
        loop {
            let next = self.watcher.timers.iter().map(|(deadline, _)| *deadline).min();
            tokio::select! {
                () = stop.cancelled() => break,
                ready = self.queue.readable() => {
                    let events = match ready {
                        Ok(mut guard) => {
                            let events = guard.get_inner().events();
                            guard.clear_ready();
                            events
                        }
                        Err(error) => Err(error),
                    };
                    match events {
                        Ok(events) => {
                            if !self.watcher.handle(events, self.queue.get_ref()).await {
                                break;
                            }
                        }
                        Err(error) => {
                            self.watcher.output.fail(kernel_failure(&error));
                            break;
                        }
                    }
                }
                () = tokio::time::sleep_until(next.unwrap_or_else(Instant::now)), if next.is_some() => {
                    self.watcher.run_timers(self.queue.get_ref()).await;
                }
            }
        }
        self.watcher.output.finish();
        stop.cancel();
    }
}

impl CrashWatcher {
    pub(super) async fn arm(
        udid: String,
        applications: Vec<InstalledApplication>,
        scanner: IosDiagnosticReportsScanner,
        output: EventSender<TrailResult<CrashEvidence>>,
    ) -> TrailResult<ArmedWatcher> {
        let device = udid.clone();
        let root = blocking(move || LaunchdSimProcessSampler::default().root_process_id(&device)).await.flatten();
        let root = root.ok_or_else(|| not_booted(&udid))?;
        let queue = KernelQueue::new().map_err(|error| kernel_failure(&error))?;
        // Reports already on disk are history, never a live crash.
        let history = scanner.clone();
        let seen_reports = blocking(move || history.report_files().into_keys().collect()).await.unwrap_or_default();
        queue.watch_process(root, true).map_err(|error| {
            LOG.debug("launchd_sim cannot be watched", &[("cause", LogValue::error(&error))]);
            not_booted(&udid)
        })?;
        let mut watcher = Self {
            udid,
            applications,
            scanner,
            output,
            root,
            started: StartedProcesses::default(),
            watched: HashMap::new(),
            folders: Vec::new(),
            seen_reports,
            report_attempts: HashMap::new(),
            timers: Vec::new(),
        };
        watcher.watch_report_folders(&queue);
        watcher.rescan(&queue).await;
        let queue = queue.into_async().map_err(|error| kernel_failure(&error))?;
        Ok(ArmedWatcher { watcher, queue })
    }

    fn watch_report_folders(&mut self, queue: &KernelQueue) {
        for directory in &self.scanner.directories {
            let folder = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_EVTONLY)
                .open(directory)
                .and_then(|folder| queue.watch_directory(&folder).map(|()| folder));
            match folder {
                Ok(folder) => self.folders.push(folder),
                Err(error) => LOG.debug(
                    "Crash report folder not watchable",
                    &[("folder", LogValue::private(directory.display())), ("cause", LogValue::error(&error))],
                ),
            }
        }
    }

    /// False once the Simulator stopped.
    async fn handle(&mut self, events: Vec<KernelEvent>, queue: &KernelQueue) -> bool {
        for event in events {
            match event {
                KernelEvent::Process { pid, exited, forked } if pid == self.root => {
                    if exited {
                        LOG.debug("launchd_sim exited; the Simulator stopped", &[("device", LogValue::id(&self.udid))]);
                        return false;
                    }
                    if forked {
                        self.rescan_soon();
                    }
                }
                KernelEvent::Process { pid, exited, .. } => {
                    if exited {
                        self.process_exited(pid, queue);
                    }
                }
                KernelEvent::DirectoryWritten => self.read_new_reports().await,
            }
        }
        true
    }

    async fn run_timers(&mut self, queue: &KernelQueue) {
        let now = Instant::now();
        let (due, pending): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.timers).into_iter().partition(|(deadline, _)| *deadline <= now);
        self.timers = pending;
        for (_, timer) in due {
            match timer {
                Timer::Rescan => self.rescan(queue).await,
                Timer::Settle(exit) => {
                    // A Simulator shutting down ends every app just before `launchd_sim`.
                    if native::process_is_gone(self.root) {
                        LOG.debug(
                            "App exit during Simulator shutdown dropped",
                            &[("device", LogValue::id(&self.udid)), ("pid", LogValue::public(exit.pid))],
                        );
                    } else {
                        self.output.send(Ok(CrashEvidence::ProcessExited(exit)));
                    }
                }
                Timer::RetryReport { name, file } => self.read_report(name, file).await,
            }
        }
    }

    fn rescan_soon(&mut self) {
        if !self.timers.iter().any(|(_, timer)| matches!(timer, Timer::Rescan)) {
            self.timers.push((Instant::now() + RESCAN_COALESCE, Timer::Rescan));
        }
    }

    async fn rescan(&mut self, queue: &KernelQueue) {
        let (root, mut started) = (self.root, std::mem::take(&mut self.started));
        let Some((started, new)) = blocking(move || {
            let new = started.take(root);
            (started, new)
        })
        .await
        else {
            return;
        };
        self.started = started;
        if self.started.awaits_launch() {
            self.rescan_soon();
        }
        for process in new {
            if !self.watched.contains_key(&process.pid) && process.executable_path.contains(USER_APPLICATION_MARKER) {
                self.watch_application(process, queue);
            }
        }
    }

    fn watch_application(&mut self, process: StartedProcess, queue: &KernelQueue) {
        let pid = process.pid;
        // The bundle's own Info.plist names the app; the installed apps are a snapshot from when
        // the watch opened and miss what was installed since (each install is a new path).
        let application_id = bundle_identifier(&process.executable_path).or_else(|| {
            self.applications
                .iter()
                .find(|application| {
                    application.bundle_path.as_deref().is_some_and(|bundle| {
                        process.executable_path.starts_with(&format!("{}/", bundle.trim_end_matches('/')))
                    })
                })
                .map(|application| application.application_id.clone())
        });
        let name = process.executable_path.rsplit('/').find(|part| !part.is_empty()).unwrap_or("?").to_owned();
        let watching = queue.watch_process(pid, false);
        self.output.send(Ok(CrashEvidence::ProcessStarted(CrashProcessStart::new(
            pid,
            application_id.clone(),
            name.clone(),
            SystemTime::now(),
        ))));
        self.watched.insert(pid, WatchedProcess { application_id, name });
        // A process that ended between the table read and the watch never fires: check once.
        if let Err(error) = watching {
            LOG.debug(
                "An app process could not be watched",
                &[("pid", LogValue::public(pid)), ("cause", LogValue::error(&error))],
            );
            self.process_exited(pid, queue);
        } else if native::process_is_gone(pid) {
            self.process_exited(pid, queue);
        }
    }

    fn process_exited(&mut self, pid: i32, queue: &KernelQueue) {
        let Some(process) = self.watched.remove(&pid) else { return };
        queue.unwatch_process(pid);
        let now = SystemTime::now();
        let exit = CrashProcessExit::new(
            pid,
            process.application_id,
            process.name,
            now,
            CrashSource::new(CrashSourceKind::ProcessExit, Some(format!("pid {pid}")), None, None, now, None),
            None,
            None,
        );
        // At once, so an action in flight waits for the crash evidence instead of answering first.
        self.output.send(Ok(CrashEvidence::ProcessEnded(exit.clone())));
        self.timers.push((Instant::now() + SHUTDOWN_SETTLE, Timer::Settle(exit)));
    }

    async fn read_new_reports(&mut self) {
        let scanner = self.scanner.clone();
        let files = blocking(move || scanner.report_files()).await.unwrap_or_default();
        for (name, file) in files {
            if !self.seen_reports.contains(&name) {
                self.read_report(name, file).await;
            }
        }
    }

    async fn read_report(&mut self, name: String, file: PathBuf) {
        if self.seen_reports.contains(&name) {
            return;
        }
        let (scanner, udid, path) = (self.scanner.clone(), self.udid.clone(), file.clone());
        let report = blocking(move || scanner.read(&path, &udid, SystemTime::now())).await.flatten();
        if let Some(report) = report {
            self.report_attempts.remove(&name);
            self.seen_reports.insert(name);
            self.output.send(Ok(CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::Live)));
            return;
        }
        // Another device's report, or one still being written: read again a few times.
        let attempts = self.report_attempts.get(&name).copied().unwrap_or(0) + 1;
        if attempts >= REPORT_MAXIMUM_ATTEMPTS {
            self.report_attempts.remove(&name);
            self.seen_reports.insert(name);
            return;
        }
        self.report_attempts.insert(name.clone(), attempts);
        self.timers.push((Instant::now() + REPORT_RETRY_DELAY, Timer::RetryReport { name, file }));
    }
}
