//! Which application is in front on an Android device: ActivityManager's `logcat` events, and a
//! pull of the activity stack and process list to bootstrap and recover.

use std::collections::{BTreeSet, HashSet};
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use regex::Regex;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::Notify;
use tokio::task::JoinHandle;
use trail_application::ApplicationContextObservationStream;
use trail_base::{
    Buffering, ContinuousRuntimeClock, EventSender, SharedClock, ThrowingEventSender, ThrowingEventStream, TrailError,
    TrailErrorCode, TrailResult, Yielded, event_stream, throwing_event_stream,
};
use trail_runtime::{ApplicationContextFields, ApplicationContextObservation, ApplicationRunState, ApplicationSurface};

use crate::command::{
    AndroidCommand, CommandResult, CommandRunner, CommandTermination, SharedCommandRunner, mdns_overrides,
};
use crate::device_user::AndroidDeviceUserResolver;
use crate::log::{APPLICATIONS as LOG, error_field, private};
use crate::shell_command::{AndroidShellCommand, AndroidShellWord};

const COMMAND_TIMEOUT: Duration = Duration::from_secs(10);
const PROCESS_LIST_MARKER: &str = "--trail-process-list--";

/// A line stream of one long-lived command, and how to stop it.
pub struct AndroidApplicationContextEventStream {
    pub lines: ThrowingEventStream<String, TrailError>,
    cancel: Arc<dyn Fn() + Send + Sync>,
}

impl AndroidApplicationContextEventStream {
    pub fn new(lines: ThrowingEventStream<String, TrailError>, cancel: impl Fn() + Send + Sync + 'static) -> Self {
        Self { lines, cancel: Arc::new(cancel) }
    }

    pub fn canceller(&self) -> Arc<dyn Fn() + Send + Sync> {
        Arc::clone(&self.cancel)
    }

    pub fn cancel(&self) {
        (self.cancel)();
    }
}

pub trait AndroidApplicationContextEventStreamOpening: Send + Sync {
    fn open(&self, command: AndroidCommand) -> AndroidApplicationContextEventStream;
}

/// The line stream of one long-lived `adb` command (the ActivityManager `logcat`, the App Data
/// `inotifyd`). Cancelling it kills and reaps `adb`.
#[derive(Debug, Clone)]
pub struct AndroidSubprocessApplicationContextEventStreamOpener {
    /// Names the stream in its errors ("The {stream_name} event buffer overflowed.").
    stream_name: String,
    /// Lines held for a consumer that is behind.
    buffer_limit: usize,
    /// Whether a line the full buffer drops fails the stream (the ActivityManager replays its
    /// events, so a lost one is a wrong state) or is let go (a "read again" signal, where the
    /// newest lines say as much).
    fails_on_overflow: bool,
}

impl Default for AndroidSubprocessApplicationContextEventStreamOpener {
    fn default() -> Self {
        Self::new("Android application-context", 64, true)
    }
}

impl AndroidSubprocessApplicationContextEventStreamOpener {
    pub fn new(stream_name: impl Into<String>, buffer_limit: usize, fails_on_overflow: bool) -> Self {
        Self { stream_name: stream_name.into(), buffer_limit, fails_on_overflow }
    }
}

impl AndroidApplicationContextEventStreamOpening for AndroidSubprocessApplicationContextEventStreamOpener {
    fn open(&self, command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let (sender, lines) = throwing_event_stream(Buffering::Newest(self.buffer_limit));
        let stop = Arc::new(Notify::new());
        let terminated = Arc::clone(&stop);
        sender.on_termination(move |_| terminated.notify_one());
        let stopped = Arc::clone(&stop);
        let finisher = sender.clone();
        let options = self.clone();
        tokio::spawn(async move { options.follow(command, sender, stopped).await });
        AndroidApplicationContextEventStream::new(lines, move || {
            stop.notify_one();
            finisher.finish();
        })
    }
}

impl AndroidSubprocessApplicationContextEventStreamOpener {
    async fn follow(self, command: AndroidCommand, sender: ThrowingEventSender<String, TrailError>, stop: Arc<Notify>) {
        let outcome = tokio::select! {
            outcome = self.read(&command, &sender) => outcome,
            // The child is dropped with the read, which kills it.
            () = stop.notified() => Ok(()),
        };
        match outcome {
            Ok(()) => sender.finish(),
            Err(error) => sender.fail(error),
        }
    }

    async fn read(
        &self,
        command: &AndroidCommand,
        sender: &ThrowingEventSender<String, TrailError>,
    ) -> TrailResult<()> {
        let name = &self.stream_name;
        let failed = |error: std::io::Error| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, format!("The {name} event stream failed."))
                .retryable(true)
                .detail("causeType", error.kind().to_string())
        };
        let mut child = tokio::process::Command::new(&command.executable)
            .args(&command.arguments)
            .envs(mdns_overrides())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(failed)?;
        let Some(standard_output) = child.stdout.take() else {
            return Err(failed(std::io::Error::other("no output pipe")));
        };
        let mut output = BufReader::new(standard_output);
        let mut line = Vec::new();
        loop {
            line.clear();
            if output.read_until(b'\n', &mut line).await.map_err(failed)? == 0 {
                break;
            }
            let text = String::from_utf8_lossy(&line);
            let text = text.trim_end_matches(['\n', '\r']).to_owned();
            match sender.send(text) {
                Yielded::Enqueued => {}
                Yielded::Dropped(_) if !self.fails_on_overflow => {}
                Yielded::Dropped(_) => {
                    return Err(TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        format!("The {name} event buffer overflowed."),
                    )
                    .retryable(true));
                }
                Yielded::Terminated(_) => return Ok(()),
            }
        }
        let status = child.wait().await.map_err(failed)?;
        if status.success() {
            return Ok(());
        }
        let termination = status
            .code()
            .map_or_else(|| format!("signaled({})", crate::command::signal(status)), |code| format!("exited({code})"));
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            format!("The {name} event stream ended unexpectedly."),
        )
        .retryable(true)
        .detail("termination", termination))
    }
}

struct Observer {
    id: u64,
    task: JoinHandle<()>,
    cancel: Arc<dyn Fn() + Send + Sync>,
    sender: EventSender<TrailResult<ApplicationContextObservation>>,
}

struct State {
    sequence: u64,
    foreground_application_id: Option<String>,
    /// The apps ActivityManager has been seen start and die since the observer opened.
    running: AndroidRunningApplications,
    /// The last surface reported, re-sent when only what runs changed.
    last_surface: ApplicationSurface,
    launcher_resolution_attempted: bool,
    launcher_application_id: Option<String>,
    observer: Option<Observer>,
    next_observer: u64,
    /// A system window the activity stack does not report covers the screen (the keyguard of a
    /// physical device): while set, every observation is system UI, never the app underneath.
    system_overlay_owner: Option<String>,
}

struct Inner {
    serial: String,
    adb_path: PathBuf,
    runner: SharedCommandRunner,
    opener: Arc<dyn AndroidApplicationContextEventStreamOpening>,
    clock: SharedClock,
    generation: u64,
    user_resolver: AndroidDeviceUserResolver,
    state: Mutex<State>,
}

/// Cloning gives another handle to the same provider.
#[derive(Clone)]
pub struct AndroidApplicationContextProvider(Arc<Inner>);

impl AndroidApplicationContextProvider {
    /// Window focus, resumed activities and running processes in one round trip.
    pub fn reconcile_script() -> String {
        // The notification shade takes window focus without starting an Activity.
        format!(
            "dumpsys window displays | grep 'mCurrentFocus='; dumpsys activity activities; echo '{PROCESS_LIST_MARKER}'; ps -A -o NAME="
        )
    }

    pub fn split_reconcile_output(output: &str) -> (&str, Option<&str>) {
        match output.split_once(PROCESS_LIST_MARKER) {
            Some((activities, processes)) => (activities, Some(processes)),
            None => (output, None),
        }
    }

    pub const LOGCAT_ARGUMENTS: [&'static str; 8] =
        ["logcat", "-T", "1", "-v", "brief", "ActivityTaskManager:I", "ActivityManager:I", "*:S"];

    pub fn new(
        serial: impl Into<String>,
        adb_path: impl Into<PathBuf>,
        runner: SharedCommandRunner,
        generation: u64,
    ) -> Self {
        Self::with_sources(
            serial,
            adb_path,
            runner,
            Arc::new(AndroidSubprocessApplicationContextEventStreamOpener::default()),
            ContinuousRuntimeClock::shared(),
            generation,
        )
    }

    pub fn with_sources(
        serial: impl Into<String>,
        adb_path: impl Into<PathBuf>,
        runner: SharedCommandRunner,
        opener: Arc<dyn AndroidApplicationContextEventStreamOpening>,
        clock: SharedClock,
        generation: u64,
    ) -> Self {
        Self(Arc::new(Inner {
            serial: serial.into(),
            adb_path: adb_path.into(),
            runner,
            opener,
            clock,
            generation,
            user_resolver: AndroidDeviceUserResolver::new(),
            state: Mutex::new(State {
                sequence: 0,
                foreground_application_id: None,
                running: AndroidRunningApplications::default(),
                last_surface: ApplicationSurface::Unknown,
                launcher_resolution_attempted: false,
                launcher_application_id: None,
                observer: None,
                next_observer: 0,
                system_overlay_owner: None,
            }),
        }))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update is complete before the lock is released.
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn observe(&self) -> TrailResult<ApplicationContextObservationStream> {
        let mut state = self.lock();
        if state.observer.is_some() {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "The Android application-context observer is already running.",
            ));
        }
        let mut arguments = vec!["-s".to_owned(), self.0.serial.clone()];
        arguments.extend(Self::LOGCAT_ARGUMENTS.map(str::to_owned));
        let source = self.0.opener.open(AndroidCommand::new(self.0.adb_path.clone(), arguments));
        let (sender, stream) = event_stream(Buffering::Newest(16));
        state.next_observer += 1;
        let id = state.next_observer;

        let cancelled = Arc::new(AtomicBool::new(false));
        let cancel: Arc<dyn Fn() + Send + Sync> = {
            let cancelled = Arc::clone(&cancelled);
            let cancel_source = source.canceller();
            Arc::new(move || {
                cancelled.store(true, Ordering::SeqCst);
                cancel_source();
            })
        };
        let terminated = Arc::clone(&cancel);
        sender.on_termination(move |_| terminated());

        let provider = Arc::downgrade(&self.0);
        let task = tokio::spawn(consume_lines(provider, source, sender.clone(), cancelled, id));
        state.observer = Some(Observer { id, task, cancel, sender });
        Ok(stream)
    }

    pub async fn stop(&self) {
        let Some(observer) = self.lock().observer.take() else { return };
        (observer.cancel)();
        if let Err(error) = observer.task.await {
            LOG.debug("android_context_observer_failed", &[error_field(&error)]);
        }
    }

    fn observer_did_finish(&self, id: u64) {
        let mut state = self.lock();
        if state.observer.as_ref().is_some_and(|observer| observer.id == id) {
            state.observer = None;
        }
    }

    /// Sets or clears the system window over the screen. A change is pushed to a live observer at
    /// once. Cleared, the screen under it is read again: what ActivityManager said while the window
    /// was up (its own system UI events) is not the app.
    pub async fn set_system_overlay(&self, owner: Option<String>) {
        let sender = {
            let mut state = self.lock();
            if state.system_overlay_owner == owner {
                return;
            }
            let covered = owner.is_some();
            state.system_overlay_owner = owner;
            let Some(sender) = state.observer.as_ref().map(|observer| observer.sender.clone()) else {
                return;
            };
            if covered {
                let surface = state.last_surface.clone();
                self.emit(&mut state, surface, &sender);
                return;
            }
            sender
        };
        match self.reconcile().await {
            Ok(observation) => {
                sender.send(Ok(observation));
            }
            Err(error) => {
                LOG.debug(
                    "android_context_overlay_clear_reconcile_failed",
                    &[("serial", private(&self.0.serial)), error_field(&error)],
                );
                let mut state = self.lock();
                let surface = state.last_surface.clone();
                self.emit(&mut state, surface, &sender);
            }
        }
    }

    /// The device rebooted inside the Session: nothing it knew of the foreground holds.
    pub fn device_rebooted(&self) {
        let mut state = self.lock();
        state.foreground_application_id = None;
        state.running = AndroidRunningApplications::default();
        state.last_surface = ApplicationSurface::Unknown;
    }

    pub async fn reconcile(&self) -> TrailResult<ApplicationContextObservation> {
        let result = self.run(vec!["shell".to_owned(), Self::reconcile_script()]).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not reconcile the foreground Android application.",
            )
            .retryable(true)
            .detail("termination", describe(result.termination)));
        }
        let (activities, processes) = Self::split_reconcile_output(&result.standard_output);
        // The process list is the whole record at this instant: an app absent from it does not run,
        // even when this provider never saw it start or die.
        if let Some(processes) = processes {
            self.lock().running.reset(AndroidActivityManagerLineParser::application_ids_in_process_list(processes));
        }
        let mut surface = AndroidActivityManagerLineParser::dumpsys_surface(activities);
        if let ApplicationSurface::Application(application_id) = &surface
            && Some(application_id) == self.resolved_launcher_application_id().await?.as_ref()
        {
            surface = ApplicationSurface::Home;
        }
        let mut state = self.lock();
        // Right after a force-stop the activity stack still lists the dead app as resumed for a
        // moment (measured ~2 s on Android 36); the process list read with it already knows.
        if processes.is_some()
            && let ApplicationSurface::Application(application_id) = &surface
            && state.running.state().and_then(|run| run.is_running(application_id)) == Some(false)
        {
            surface = ApplicationSurface::Unknown;
        }
        match &surface {
            ApplicationSurface::Application(application_id) => {
                state.foreground_application_id = Some(application_id.clone());
            }
            ApplicationSurface::Home | ApplicationSurface::Unknown => state.foreground_application_id = None,
            ApplicationSurface::SystemUi { .. } => {}
        }
        state.last_surface = surface.clone();
        self.next_observation(&mut state, surface)
    }

    async fn run(&self, arguments: Vec<String>) -> TrailResult<CommandResult> {
        let mut all = vec!["-s".to_owned(), self.0.serial.clone()];
        all.extend(arguments);
        let command = AndroidCommand::new(self.0.adb_path.clone(), all);
        self.0.runner.run(command, COMMAND_TIMEOUT).await.map_err(|error| {
            TrailError::new(
                if error.kind == crate::command::CommandErrorKind::TimedOut {
                    TrailErrorCode::Timeout
                } else {
                    TrailErrorCode::HostTransportUnavailable
                },
                error.message,
            )
            .retryable(true)
            .detail("executorCode", error.code())
        })
    }

    async fn resolved_launcher_application_id(&self) -> TrailResult<Option<String>> {
        {
            let state = self.lock();
            if state.launcher_resolution_attempted {
                return Ok(state.launcher_application_id.clone());
            }
        }
        let user = self.0.user_resolver.current(&self.0.adb_path, &self.0.serial, &self.0.runner).await;
        let mut words: Vec<AndroidShellWord> =
            ["cmd", "package", "resolve-activity"].map(AndroidShellWord::from).to_vec();
        words.extend(user.words());
        words.extend(
            ["--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"]
                .map(AndroidShellWord::from),
        );
        let result = self.run(AndroidShellCommand::new(words).adb_arguments()).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not resolve the Android Home application.",
            )
            .retryable(true)
            .detail("termination", describe(result.termination)));
        }
        let Some(resolved) = AndroidActivityManagerLineParser::launcher_application_id(&result.standard_output) else {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Home application could not be identified.",
            )
            .retryable(true));
        };
        let mut state = self.lock();
        state.launcher_application_id = Some(resolved);
        state.launcher_resolution_attempted = true;
        Ok(state.launcher_application_id.clone())
    }

    fn consume(&self, line: &str, sender: &EventSender<TrailResult<ApplicationContextObservation>>) {
        let Some(event) = AndroidActivityManagerLineParser::event(line) else { return };
        let mut state = self.lock();
        // Only a change to an app already known to run (or to have died) is reported: the system
        // starts and kills its own processes all the time.
        let Some(run_changed) = state.running.apply(&event) else { return };
        let surface = match event {
            // A process start says nothing of the screen.
            AndroidActivityManagerEvent::Started(_) => {
                if !run_changed {
                    return;
                }
                state.last_surface.clone()
            }
            AndroidActivityManagerEvent::Foreground(application_id) => {
                state.foreground_application_id = Some(application_id.clone());
                ApplicationSurface::Application(application_id)
            }
            AndroidActivityManagerEvent::Home => {
                state.foreground_application_id = None;
                ApplicationSurface::Home
            }
            // System UI is an overlay. Keep the underlying package only for filtering a later exit
            // event; the emitted surface remains explicit and never masquerades as an app.
            AndroidActivityManagerEvent::SystemUi(owner) => ApplicationSurface::SystemUi { owner: Some(owner) },
            AndroidActivityManagerEvent::Exited(application_id) => {
                let was_foreground = state.foreground_application_id.as_ref() == Some(&application_id);
                // The death of an app behind the screen still changes what runs.
                if !was_foreground && !run_changed {
                    return;
                }
                if was_foreground {
                    state.foreground_application_id = None;
                    // An exit proves that the previous app is gone, but not whether Home or another
                    // app is now frontmost. The next explicit push (or heartbeat pull) resolves the
                    // surface.
                    ApplicationSurface::Unknown
                } else {
                    state.last_surface.clone()
                }
            }
        };
        self.emit(&mut state, surface, sender);
    }

    fn emit(
        &self,
        state: &mut State,
        surface: ApplicationSurface,
        sender: &EventSender<TrailResult<ApplicationContextObservation>>,
    ) {
        state.last_surface = surface.clone();
        let failure = match self.next_observation(state, surface) {
            Ok(observation) => match sender.send(Ok(observation)) {
                Yielded::Enqueued | Yielded::Terminated(_) => return,
                Yielded::Dropped(_) => TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android application-context observation buffer overflowed.",
                )
                .retryable(true),
            },
            Err(error) => error,
        };
        sender.send(Err(failure));
        sender.finish();
    }

    fn next_observation(
        &self,
        state: &mut State,
        surface: ApplicationSurface,
    ) -> TrailResult<ApplicationContextObservation> {
        state.sequence = state.sequence.wrapping_add(1);
        let surface = match &state.system_overlay_owner {
            Some(owner) => ApplicationSurface::SystemUi { owner: Some(owner.clone()) },
            None => surface,
        };
        ApplicationContextObservation::new(ApplicationContextFields {
            surface,
            visible_application_ids: None,
            evidence: None,
            run_state: state.running.state(),
            home_application_id: state.launcher_application_id.clone(),
            generation: self.0.generation,
            sequence: state.sequence,
            observed_at_monotonic_nanoseconds: self.0.clock.now(),
        })
    }
}

async fn consume_lines(
    provider: Weak<Inner>,
    mut source: AndroidApplicationContextEventStream,
    sender: EventSender<TrailResult<ApplicationContextObservation>>,
    cancelled: Arc<AtomicBool>,
    id: u64,
) {
    let failure = loop {
        match source.lines.next().await {
            Ok(Some(line)) => {
                let Some(inner) = provider.upgrade() else { return };
                if !cancelled.load(Ordering::SeqCst) {
                    AndroidApplicationContextProvider(inner).consume(&line, &sender);
                }
            }
            Ok(None) if cancelled.load(Ordering::SeqCst) => break None,
            Ok(None) => {
                break Some(
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The ActivityManager event stream ended.",
                    )
                    .retryable(true),
                );
            }
            Err(error) => break Some(error),
        }
    };
    if let Some(error) = failure {
        sender.send(Err(error));
    }
    sender.finish();
    if let Some(inner) = provider.upgrade() {
        AndroidApplicationContextProvider(inner).observer_did_finish(id);
    }
}

fn describe(termination: CommandTermination) -> String {
    match termination {
        CommandTermination::Exited(code) => format!("exited({code})"),
        CommandTermination::Signaled(signal) => format!("signaled({signal})"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidActivityManagerEvent {
    Foreground(String),
    /// ActivityManager started the app's process (`Start proc`), in front or not.
    Started(String),
    Exited(String),
    Home,
    SystemUi(String),
}

const SYSTEM_UI_PACKAGES: [&str; 4] = [
    "com.android.systemui",
    "com.google.android.permissioncontroller",
    "com.android.permissioncontroller",
    "com.android.packageinstaller",
];

/// A pattern written in this file, so it always compiles.
fn expression(pattern: &str) -> Regex {
    #[allow(clippy::expect_used, reason = "the patterns are constants of this file")]
    Regex::new(pattern).expect("a valid constant pattern")
}

static START: LazyLock<Regex> =
    LazyLock::new(|| expression(r"START u0 \{[^}]*\bcmp=([A-Za-z0-9._]+)\/([A-Za-z0-9._$]*)"));
static HOME: LazyLock<Regex> = LazyLock::new(|| expression(r"cat=\[android\.intent\.category\.HOME\]"));
static DISPLAYED: LazyLock<Regex> = LazyLock::new(|| expression(r"Displayed ([A-Za-z0-9._]+)\/([A-Za-z0-9._$]*)"));
static START_PROCESS: LazyLock<Regex> =
    LazyLock::new(|| expression(r"Start proc \d+:([A-Za-z0-9._]+)(?::[A-Za-z0-9._]+)?\/"));
static KILLING: LazyLock<Regex> = LazyLock::new(|| expression(r"Killing (\d+):([A-Za-z0-9._]+)\/"));
static DIED: LazyLock<Regex> =
    LazyLock::new(|| expression(r"Force removing ActivityRecord\{(\S+)\s+u\d+\s+([A-Za-z0-9._]+)\/"));
static RESUMED: LazyLock<Regex> = LazyLock::new(|| {
    expression(
        r"(?:topResumedActivity|mResumedActivity|ResumedActivity)\s*[:=]\s*ActivityRecord\{([^\s]+)\s+u\d+\s+([^\s/]+)\/[^\s}]*",
    )
});

pub struct AndroidActivityManagerLineParser;

impl AndroidActivityManagerLineParser {
    pub fn event(line: &str) -> Option<AndroidActivityManagerEvent> {
        use AndroidActivityManagerEvent as Event;
        let capture = |expression: &Regex, index: usize| {
            expression.captures(line).and_then(|captures| captures.get(index)).map(|m| m.as_str().to_owned())
        };
        if let Some(application_id) = capture(&KILLING, 2).or_else(|| capture(&DIED, 2)) {
            return Some(Event::Exited(application_id));
        }
        if let Some(application_id) = capture(&START_PROCESS, 1) {
            return Some(Event::Started(application_id));
        }
        if let Some(application_id) = capture(&START, 1) {
            if HOME.is_match(line) {
                return Some(Event::Home);
            }
            return Some(classify(application_id));
        }
        capture(&DISPLAYED, 1).map(classify)
    }

    pub fn replay<'a>(lines: impl IntoIterator<Item = &'a str>) -> ApplicationSurface {
        use AndroidActivityManagerEvent as Event;
        let mut foreground: Option<String> = None;
        let mut surface = ApplicationSurface::Unknown;
        for event in lines.into_iter().filter_map(Self::event) {
            match event {
                Event::Foreground(application_id) => {
                    foreground = Some(application_id.clone());
                    surface = ApplicationSurface::Application(application_id);
                }
                Event::Home => {
                    foreground = None;
                    surface = ApplicationSurface::Home;
                }
                Event::SystemUi(owner) => surface = ApplicationSurface::SystemUi { owner: Some(owner) },
                Event::Started(_) => {}
                Event::Exited(application_id) => {
                    if foreground.as_ref() == Some(&application_id) {
                        foreground = None;
                        surface = ApplicationSurface::Unknown;
                    }
                }
            }
        }
        surface
    }

    /// Process names from `ps -A -o NAME=`, as application IDs: `com.app:remote` is `com.app`;
    /// kernel threads (`[kworker/…]`) and native daemons are kept, harmless as IDs no app has.
    pub fn application_ids_in_process_list(output: &str) -> HashSet<String> {
        output
            .split(['\n', '\r'])
            .map(str::trim)
            .filter(|name| !name.is_empty() && !name.starts_with('['))
            .filter_map(|name| name.split(':').find(|part| !part.is_empty()))
            .map(str::to_owned)
            .collect()
    }

    pub fn dumpsys_surface(output: &str) -> ApplicationSurface {
        if output.trim().is_empty() {
            return ApplicationSurface::Unknown;
        }
        if output.lines().any(|line| {
            line.trim().starts_with("mCurrentFocus=Window{") && line.trim().ends_with(" NotificationShade}")
        }) {
            return ApplicationSurface::SystemUi { owner: Some("com.android.systemui".to_owned()) };
        }
        let Some(application_id) = RESUMED.captures(output).and_then(|captures| captures.get(2)) else {
            return ApplicationSurface::Home;
        };
        let application_id = application_id.as_str().to_owned();
        if SYSTEM_UI_PACKAGES.contains(&application_id.as_str()) {
            ApplicationSurface::SystemUi { owner: Some(application_id) }
        } else {
            ApplicationSurface::Application(application_id)
        }
    }

    pub fn launcher_application_id(output: &str) -> Option<String> {
        let line = output.split(['\n', '\r']).map(str::trim).rfind(|line| line.find('/').is_some_and(|at| at > 0))?;
        line.split_once('/').map(|(application_id, _)| application_id.to_owned())
    }
}

fn classify(application_id: String) -> AndroidActivityManagerEvent {
    if SYSTEM_UI_PACKAGES.contains(&application_id.as_str()) {
        AndroidActivityManagerEvent::SystemUi(application_id)
    } else {
        AndroidActivityManagerEvent::Foreground(application_id)
    }
}

/// The apps ActivityManager was seen start and die. The logcat stream starts at the observer's open
/// (`-T 1`), so the record is never complete: an app it never saw is not known either way. Measured
/// on Android 36: `am force-stop` logs `Killing <pid>:<package>/…` and then
/// `Force removing ActivityRecord{… <package>/…}`; a cold start logs `Start proc <pid>:<package>/…`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidRunningApplications {
    pub running: BTreeSet<String>,
    pub ended: BTreeSet<String>,
    /// A process list was read: an app absent from `running` does not run.
    pub complete: bool,
    /// Apps seen in front: only their death is worth an observation, not a system process's.
    pub followed: BTreeSet<String>,
}

impl AndroidRunningApplications {
    pub fn state(&self) -> Option<ApplicationRunState> {
        (self.complete || !self.running.is_empty() || !self.ended.is_empty())
            .then(|| ApplicationRunState::new(self.running.clone(), self.ended.clone(), self.complete))
    }

    /// A process list read now replaces what the events told.
    pub fn reset(&mut self, processes: impl IntoIterator<Item = String>) {
        let processes: BTreeSet<String> = processes.into_iter().collect();
        self.ended.extend(self.running.difference(&processes).cloned());
        self.ended.retain(|id| !processes.contains(id));
        self.running = processes;
        self.complete = true;
    }

    /// Applies `event`. Returns whether a known app's run changed, `false` when the event is not
    /// about running, and `None` for a process the record does not follow (a system process).
    pub fn apply(&mut self, event: &AndroidActivityManagerEvent) -> Option<bool> {
        use AndroidActivityManagerEvent as Event;
        match event {
            Event::Foreground(application_id) => {
                let changed = !self.running.contains(application_id);
                self.running.insert(application_id.clone());
                self.ended.remove(application_id);
                self.followed.insert(application_id.clone());
                Some(changed)
            }
            // A relaunch of an app seen die is reported; any other start only keeps a complete
            // record true, without an observation.
            Event::Started(application_id) => {
                if self.ended.remove(application_id) {
                    self.running.insert(application_id.clone());
                    return Some(true);
                }
                if !self.complete {
                    return None;
                }
                self.running.insert(application_id.clone());
                Some(false)
            }
            Event::Exited(application_id) => {
                let was_running = self.running.remove(application_id);
                self.ended.insert(application_id.clone());
                Some(was_running && self.followed.contains(application_id))
            }
            Event::Home | Event::SystemUi(_) => Some(false),
        }
    }
}
