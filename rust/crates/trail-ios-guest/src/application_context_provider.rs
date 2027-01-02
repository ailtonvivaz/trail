//! Which application is in front on a Simulator: SpringBoard's FrontBoard log, streamed, and read
//! back from the boot on to bootstrap and recover.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use chrono::{Local, NaiveDateTime, TimeZone as _};
use trail_application::ApplicationContextObservationStream;
use trail_base::{
    Buffering, ContinuousRuntimeClock, EventSender, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_ios_toolchain::{
    IosSimulatorBootIdentityResolver, SharedCommandExecutor, SimulatorCommand, SubprocessCommandExecutor,
};
use trail_runtime::{ApplicationContextFields, ApplicationContextObservation, ApplicationSurface};

use crate::front_board::{
    FrontBoardEvent, FrontBoardLineParser, FrontBoardRunningApplications, FrontBoardVisibleApplications,
};
use crate::log_stream::{IosSimulatorLogStream, IosSimulatorLogStreamLauncher, IosSimulatorLogStreamLaunching};
use crate::process_identity::IosSimulatorProcessIdentity;

const RECONCILE_TIMEOUT: Duration = Duration::from_secs(8);
/// Switching apps logs the old one's `Background` before the new one's `Foreground`.
const HOME_SETTLE: Duration = Duration::from_millis(200);
/// What `log stream` prints in place of lines it lost.
const MESSAGES_DROPPED: &str = "=== Messages dropped during live streaming";
/// Compact log lines start with `yyyy-MM-dd HH:mm:ss.SSS`.
const TIMESTAMP_LENGTH: usize = 23;

/// Seconds since the guest booted; `None` when unknown. Nothing before the boot can be the current
/// foreground, so history is read from the boot on.
pub type SecondsSinceBoot = Arc<dyn Fn() -> Option<u64> + Send + Sync>;

pub type ApplicationContextSender = EventSender<TrailResult<ApplicationContextObservation>>;

pub struct IosSimulatorApplicationContextOptions {
    pub xcrun_path: String,
    pub command_executor: SharedCommandExecutor,
    pub log_streams: Arc<dyn IosSimulatorLogStreamLaunching>,
    pub clock: SharedClock,
    pub generation: u64,
    /// Read from the host's `launchd_sim` when not given.
    pub seconds_since_boot: Option<SecondsSinceBoot>,
}

impl Default for IosSimulatorApplicationContextOptions {
    fn default() -> Self {
        Self {
            xcrun_path: "/usr/bin/xcrun".to_owned(),
            command_executor: Arc::new(SubprocessCommandExecutor),
            log_streams: Arc::new(IosSimulatorLogStreamLauncher),
            clock: ContinuousRuntimeClock::shared(),
            generation: 1,
            seconds_since_boot: None,
        }
    }
}

#[derive(Default)]
struct State {
    sequence: u64,
    visible: FrontBoardVisibleApplications,
    /// Which apps run, from the same FrontBoard record; complete once the history read covered
    /// the boot.
    running: FrontBoardRunningApplications,
    pending_home: Option<OwnedTask<()>>,
    /// Counts live FrontBoard transitions, so a reconcile that raced one does not win.
    live_transition_count: u64,
    live_surface: Option<ApplicationSurface>,
    live_visible: Vec<String>,
}

struct Inner {
    udid: String,
    options: IosSimulatorApplicationContextOptions,
    seconds_since_boot: SecondsSinceBoot,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct IosSimulatorApplicationContextProvider {
    inner: Arc<Inner>,
}

impl IosSimulatorApplicationContextProvider {
    pub fn new(udid: impl Into<String>, mut options: IosSimulatorApplicationContextOptions) -> Self {
        let udid = udid.into();
        let seconds_since_boot = options.seconds_since_boot.take().unwrap_or_else(|| {
            let udid = udid.clone();
            Arc::new(move || IosSimulatorBootIdentityResolver::default().seconds_since_boot(&udid, SystemTime::now()))
        });
        Self { inner: Arc::new(Inner { udid, options, seconds_since_boot, state: Mutex::default() }) }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        // Every update is complete before the lock is released.
        self.inner.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn log_command(&self, arguments: &[&str]) -> SimulatorCommand {
        let mut all = vec!["simctl", "spawn", self.inner.udid.as_str(), "log"];
        all.extend_from_slice(arguments);
        SimulatorCommand::new(self.inner.options.xcrun_path.clone(), all)
    }

    pub fn observe(&self) -> TrailResult<ApplicationContextObservationStream> {
        let source = self.inner.options.log_streams.launch(self.log_command(&[
            "stream",
            "--style",
            "compact",
            "--level",
            "debug",
            "--predicate",
            FrontBoardLineParser::LOG_PREDICATE,
        ]));
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let stop = source.stopper();
        let consumer = OwnedTask::spawn(consume_lines(Arc::downgrade(&self.inner), source, sender.clone()));
        sender.on_termination(move |_| {
            stop();
            drop(consumer);
        });
        Ok(stream)
    }

    /// An app left in front longer than the window reads as `unknown`. Measured on iOS 27.2:
    /// 2h costs ~1.4s against ~1.2s for 10m; 6h ~3s; the whole log ~11s. A guest whose log grew
    /// large (an iPhone Duo after many boots) took 9.4s for 2h, past the deadline, so the window
    /// also stops at the boot: the history before it cannot hold the current foreground.
    pub async fn reconcile(&self) -> TrailResult<ApplicationContextObservation> {
        let transitions_before = self.state().live_transition_count;
        // One reading: the window, the cut and the coverage must describe the same boot.
        let seconds_since_boot = (self.inner.seconds_since_boot)();
        let window = Self::history_window(seconds_since_boot);
        let command = self.log_command(&[
            "show",
            "--last",
            &window,
            "--style",
            "compact",
            "--predicate",
            FrontBoardLineParser::LOG_PREDICATE,
        ]);
        let result = self.inner.options.command_executor.run(command, RECONCILE_TIMEOUT).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not reconcile the foreground iOS application.",
            )
            .retryable(true));
        }
        // The guest log survives a restart: lines from before this boot name the app that was in
        // front then, not now.
        let lines: Vec<&str> = result.standard_output.split('\n').filter(|line| !line.is_empty()).collect();
        let lines = Self::lines_since_boot(lines, seconds_since_boot, SystemTime::now());
        let mut state = self.state();
        // What the live stream saw is newer than any history of the same app.
        state.running = FrontBoardRunningApplications::replay(&lines, Self::history_covers_boot(seconds_since_boot))
            .overridden(&state.running);
        // `log show` takes over a second; a live transition in that window is newer than the
        // history it read, so the live surface stands.
        if state.live_transition_count != transitions_before
            && let Some(surface) = state.live_surface.clone()
        {
            let visible = state.live_visible.clone();
            return self.next_observation(&mut state, surface, visible, self.inner.options.clock.now());
        }
        let replayed = FrontBoardLineParser::replay_visible(&lines);
        let surface = FrontBoardLineParser::surface(replayed.as_ref());
        let visible = replayed.as_ref().map(FrontBoardVisibleApplications::on_screen).unwrap_or_default();
        // The live stack starts empty; seeding it keeps an app opened before Trail connected
        // in front when a system prompt over it comes and goes.
        if let Some(replayed) = replayed {
            state.visible = replayed;
        }
        self.next_observation(&mut state, surface, visible, self.inner.options.clock.now())
    }

    /// Whether [`history_window`](Self::history_window) reaches back to the boot: then an app the
    /// history never saw run does not run.
    pub fn history_covers_boot(seconds_since_boot: Option<u64>) -> bool {
        seconds_since_boot.is_some_and(|seconds| seconds / 60 + 2 <= 120)
    }

    /// Whole minutes covering the boot, plus one for clock skew, at most two hours.
    pub fn history_window(seconds_since_boot: Option<u64>) -> String {
        let cap = 120_u64;
        let minutes = seconds_since_boot.map_or(cap, |seconds| cap.min(seconds / 60 + 2));
        format!("{minutes}m")
    }

    /// `lines` from the boot on. The boot is `now - seconds_since_boot`, three seconds earlier for
    /// the truncated seconds and clock skew (the stale lines this drops are tens of seconds
    /// older). Compact lines start with a timestamp in local time; a line with no readable
    /// timestamp continues the entry before it and is kept or dropped with it. Everything is kept
    /// when the boot is unknown.
    pub fn lines_since_boot<S: AsRef<str>>(lines: Vec<S>, seconds_since_boot: Option<u64>, now: SystemTime) -> Vec<S> {
        let Some(seconds_since_boot) = seconds_since_boot else { return lines };
        let Some(boot) = now.checked_sub(Duration::from_secs(seconds_since_boot.saturating_add(3))) else {
            return lines;
        };
        let mut keeping = true;
        lines
            .into_iter()
            .filter(|line| {
                if let Some(date) = line_time(line.as_ref()) {
                    keeping = date >= boot;
                }
                keeping
            })
            .collect()
    }

    /// When the guest wrote `line`, on the clock that reads `now` at `wall_now`. The stream of a
    /// busy Mac delivers a line late, and what it tells is from then. `now` for a line that does not
    /// say.
    pub fn written_at(line: &str, wall_now: SystemTime, now: u64) -> u64 {
        let age = line_time(line).and_then(|written| wall_now.duration_since(written).ok()).unwrap_or_default();
        now.saturating_sub(u64::try_from(age.as_nanos()).unwrap_or(u64::MAX))
    }

    /// Applies one live log line, sending what it changed.
    pub fn consume(&self, line: &str, sender: &ApplicationContextSender) {
        let Some(event) = FrontBoardLineParser::event(line) else { return };
        let mut state = self.state();
        state.live_transition_count = state.live_transition_count.wrapping_add(1);
        let previous = (state.visible.top(), state.visible.on_screen(), state.running.clone());
        state.visible.apply(&event);
        state.running.apply(&event);
        let top = state.visible.top();
        let on_screen = state.visible.on_screen();
        if top == previous.0 && on_screen == previous.1 && state.running == previous.2 {
            return;
        }
        state.pending_home = None;
        // In this order: time lost between the two readings makes the line older, never newer.
        let now = self.inner.options.clock.now();
        let written_at = Self::written_at(line, SystemTime::now(), now);
        if let Some(top) = top {
            self.send(&mut state, ApplicationSurface::Application(top), on_screen, written_at, sender);
            return;
        }
        if matches!(event, FrontBoardEvent::Terminated(_) | FrontBoardEvent::Home) {
            self.send(&mut state, ApplicationSurface::Home, Vec::new(), written_at, sender);
            return;
        }
        let inner = Arc::downgrade(&self.inner);
        let sender = sender.clone();
        state.pending_home = Some(OwnedTask::spawn(async move {
            tokio::time::sleep(HOME_SETTLE).await;
            if let Some(inner) = inner.upgrade() {
                Self { inner }.send_home_if_still_empty(&sender);
            }
        }));
    }

    fn send_home_if_still_empty(&self, sender: &ApplicationContextSender) {
        let mut state = self.state();
        if state.visible.top().is_none() {
            let now = self.inner.options.clock.now();
            self.send(&mut state, ApplicationSurface::Home, Vec::new(), now, sender);
        }
    }

    fn send(
        &self,
        state: &mut State,
        surface: ApplicationSurface,
        visible: Vec<String>,
        observed_at: u64,
        sender: &ApplicationContextSender,
    ) {
        state.live_surface = Some(surface.clone());
        state.live_visible.clone_from(&visible);
        match self.next_observation(state, surface, visible, observed_at) {
            Ok(observation) => {
                sender.send(Ok(observation));
            }
            Err(error) => {
                sender.send(Err(error));
                sender.finish();
            }
        }
    }

    fn next_observation(
        &self,
        state: &mut State,
        surface: ApplicationSurface,
        visible: Vec<String>,
        observed_at: u64,
    ) -> TrailResult<ApplicationContextObservation> {
        state.sequence = state.sequence.wrapping_add(1);
        let visible = if surface == ApplicationSurface::Home { Vec::new() } else { visible };
        ApplicationContextObservation::new(ApplicationContextFields {
            surface,
            visible_application_ids: Some(visible),
            evidence: None,
            run_state: state.running.state(),
            home_application_id: Some(IosSimulatorProcessIdentity::SPRING_BOARD_BUNDLE_IDENTIFIER.to_owned()),
            generation: self.inner.options.generation,
            sequence: state.sequence,
            observed_at_monotonic_nanoseconds: observed_at,
        })
    }
}

/// One consumer keeps log order: `Background A` after `Foreground B` must not be applied the other
/// way round.
async fn consume_lines(provider: Weak<Inner>, mut source: IosSimulatorLogStream, sender: ApplicationContextSender) {
    let reason = loop {
        match source.lines.next().await {
            // The lost lines are only in the history: ending here has it read and the stream reopened.
            Ok(Some(line)) if line.starts_with(MESSAGES_DROPPED) => break "messagesDropped",
            Ok(Some(line)) => {
                let Some(inner) = provider.upgrade() else { return };
                IosSimulatorApplicationContextProvider { inner }.consume(&line, &sender);
            }
            Ok(None) => break "exit",
            Err(_) => break "TrailError",
        }
    };
    sender.send(Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "The FrontBoard event stream ended.")
        .detail("reason", reason)));
    sender.finish();
}

fn line_time(line: &str) -> Option<SystemTime> {
    let stamp: String = line.chars().take(TIMESTAMP_LENGTH).collect();
    if stamp.len() != TIMESTAMP_LENGTH {
        return None;
    }
    let naive = NaiveDateTime::parse_from_str(&stamp, "%Y-%m-%d %H:%M:%S%.3f").ok()?;
    Local.from_local_datetime(&naive).earliest().map(SystemTime::from)
}
