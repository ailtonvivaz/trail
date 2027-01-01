//! Backoff per device service family (the iOS 27.3 appservice wedge): once a call to a service times out, further
//! calls to the same family fail fast, without touching the device, for a window that doubles on each consecutive
//! timeout (15 s, 30 s, 60 s, 120 s, capped). When the window ends exactly one probe call goes through (half-open);
//! its outcome decides: a timeout opens the next, longer window, an answer (success or a device refusal) resets.
//!
//! The tools actor is the one place every device service call passes (typed ops, generic invokes, channel opens), so
//! this is a gate there and not a decorator in the daemon: one implementation covers every caller (observations, crash
//! watcher, log companion, performance). The state machine takes the clock as an argument, so tests drive time
//! without sleeping.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use crate::generation::Failure;
use crate::tools::ToolOp;

/// First window after a timeout.
pub(crate) const BASE_WINDOW: Duration = Duration::from_secs(15);
/// Longest window.
pub(crate) const MAX_WINDOW: Duration = Duration::from_secs(120);

/// The device service a call talks to; calls of one family share a backoff.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) enum Family {
    AppService,
    InstallationProxy,
    IconService,
    FileService,
    /// DVT / instruments (deviceinfo, sysmontap, graphics, location simulation).
    Instruments,
    Pasteboard,
    Configuration,
    OsTrace,
    Notifications,
    /// A generic CoreDevice service by its RSD name (`com.apple.coredevice.appservice` is `AppService`).
    Named(String),
}

impl Family {
    /// The family of a generic CoreDevice service name.
    pub(crate) fn of_service(service: &str) -> Self {
        if service == crate::tools_process::SERVICE {
            Self::AppService
        } else if service.starts_with("com.apple.coredevice.fileservice") {
            Self::FileService
        } else {
            Self::Named(service.to_string())
        }
    }

    pub(crate) fn of_op(op: &ToolOp) -> Self {
        match op {
            ToolOp::Launch { .. } | ToolOp::Processes | ToolOp::Signal { .. } | ToolOp::Uninstall { .. } => {
                Self::AppService
            }
            ToolOp::Apps { .. } | ToolOp::Install { .. } | ToolOp::AppDetails { .. } => Self::InstallationProxy,
            ToolOp::ForegroundProcesses | ToolOp::LocationClear | ToolOp::HttpArchiveClear => Self::Instruments,
            ToolOp::Icon { .. } => Self::IconService,
            ToolOp::FileList { .. } | ToolOp::FilePull { .. } => Self::FileService,
            ToolOp::Invoke { service, .. } => Self::of_service(service),
            ToolOp::LogArchive { .. } => Self::OsTrace,
            ToolOp::PasteboardGet | ToolOp::PasteboardSetText { .. } => Self::Pasteboard,
            ToolOp::ConfigRead | ToolOp::ConfigSet { .. } => Self::Configuration,
        }
    }

    /// The name the debug log and the user message use.
    pub(crate) fn label(&self) -> String {
        match self {
            Self::AppService => "appservice".into(),
            Self::InstallationProxy => "installation_proxy".into(),
            Self::IconService => "icon service".into(),
            Self::FileService => "file service".into(),
            Self::Instruments => "instruments".into(),
            Self::Pasteboard => "pasteboard".into(),
            Self::Configuration => "configuration".into(),
            Self::OsTrace => "os_trace_relay".into(),
            Self::Notifications => "notification_proxy".into(),
            Self::Named(name) => name.clone(),
        }
    }
}

/// What a finished call says about the service.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// No answer in time.
    Timeout,
    /// The device answered (success, or a refusal: an answer too).
    Answered,
    /// Neither: the link failed or the call never reached the service. The service is not proven either way.
    Inconclusive,
}

impl Outcome {
    pub(crate) fn of<T>(result: &Result<T, Failure>) -> Self {
        match result {
            Ok(_) => Self::Answered,
            Err((kind, _)) => match *kind {
                "timeout" => Self::Timeout,
                "unavailable" | "backoff" => Self::Inconclusive,
                _ => Self::Answered,
            },
        }
    }
}

/// What the gate decides for a call about to start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Admit {
    /// Go ahead. `probe`: the one half-open call after a window.
    Go { probe: bool },
    /// Fail fast; ask again after `retry_after`.
    Wait { retry_after: Duration },
}

/// A state change worth a debug line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Change {
    Entered(Duration),
    Extended(Duration),
    Left,
}

#[derive(Debug, Default)]
struct State {
    /// Consecutive timeouts; 0 is healthy.
    timeouts: u32,
    /// End of the current window.
    until: Option<Instant>,
    /// The half-open probe is in flight.
    probing: bool,
}

#[derive(Debug, Default)]
pub(crate) struct Backoff {
    families: HashMap<Family, State>,
}

/// The window after `timeouts` consecutive timeouts (>= 1).
pub(crate) fn window_after(timeouts: u32) -> Duration {
    let doublings = timeouts.saturating_sub(1).min(8);
    BASE_WINDOW.saturating_mul(1u32 << doublings).min(MAX_WINDOW)
}

impl Backoff {
    pub(crate) fn admit(&mut self, family: &Family, now: Instant) -> Admit {
        let Some(state) = self.families.get_mut(family) else {
            return Admit::Go { probe: false };
        };
        let Some(until) = state.until else {
            return Admit::Go { probe: false };
        };
        if now < until {
            return Admit::Wait { retry_after: until - now };
        }
        if state.probing {
            // The probe is out and unanswered: nobody else goes, and a straggler waits one base window at most.
            return Admit::Wait { retry_after: BASE_WINDOW };
        }
        state.probing = true;
        Admit::Go { probe: true }
    }

    /// Records a finished call; `probe` is what `admit` returned for it.
    pub(crate) fn record(&mut self, family: &Family, now: Instant, outcome: Outcome, probe: bool) -> Option<Change> {
        let state = self.families.entry(family.clone()).or_default();
        if probe {
            state.probing = false;
        }
        match outcome {
            Outcome::Timeout => {
                if let Some(until) = state.until {
                    if now < until && !probe {
                        // A call that started before the window opened and only now gave up: same incident.
                        return None;
                    }
                }
                let extended = state.until.is_some();
                state.timeouts = state.timeouts.saturating_add(1);
                let window = window_after(state.timeouts);
                state.until = Some(now + window);
                Some(if extended { Change::Extended(window) } else { Change::Entered(window) })
            }
            Outcome::Answered => {
                if state.timeouts == 0 && state.until.is_none() {
                    return None;
                }
                *state = State::default();
                Some(Change::Left)
            }
            Outcome::Inconclusive => None,
        }
    }
}

/// The failure a gated call answers during a window. Kind `backoff`: the daemon tells it apart from a real timeout.
pub(crate) fn fail_fast(family: &Family, retry_after: Duration) -> Failure {
    let seconds = retry_after.as_secs_f64().ceil().max(1.0) as u64;
    (
        "backoff",
        format!(
            "the device did not answer recently on {}; Trail waits {seconds}s before asking again",
            family.label()
        ),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn secs(value: u64) -> Duration {
        Duration::from_secs(value)
    }

    /// Times out the family once at `now` the way a gated call would: admitted, then timed out.
    fn time_out(backoff: &mut Backoff, family: &Family, now: Instant) -> Option<Change> {
        let probe = matches!(backoff.admit(family, now), Admit::Go { probe: true });
        backoff.record(family, now, Outcome::Timeout, probe)
    }

    #[test]
    fn windows_double_and_cap() {
        let seen: Vec<u64> = (1..=7).map(|n| window_after(n).as_secs()).collect();
        assert_eq!(seen, vec![15, 30, 60, 120, 120, 120, 120]);
        assert_eq!(window_after(u32::MAX).as_secs(), 120);
    }

    #[test]
    fn consecutive_timeouts_double_the_window_and_cap() {
        let mut backoff = Backoff::default();
        let family = Family::AppService;
        let mut now = Instant::now();
        let mut windows = Vec::new();
        for _ in 0..6 {
            match time_out(&mut backoff, &family, now) {
                Some(Change::Entered(window) | Change::Extended(window)) => windows.push(window.as_secs()),
                other => panic!("expected a window, got {other:?}"),
            }
            let Admit::Wait { retry_after } = backoff.admit(&family, now) else { panic!("expected a wait") };
            now += retry_after;
        }
        assert_eq!(windows, vec![15, 30, 60, 120, 120, 120]);
    }

    #[test]
    fn fail_fast_during_the_window_and_the_remaining_time_shrinks() {
        let mut backoff = Backoff::default();
        let family = Family::InstallationProxy;
        let start = Instant::now();
        time_out(&mut backoff, &family, start);
        assert_eq!(backoff.admit(&family, start + secs(1)), Admit::Wait { retry_after: secs(14) });
        assert_eq!(backoff.admit(&family, start + secs(14)), Admit::Wait { retry_after: secs(1) });
    }

    #[test]
    fn only_one_probe_goes_when_the_window_ends() {
        let mut backoff = Backoff::default();
        let family = Family::AppService;
        let start = Instant::now();
        time_out(&mut backoff, &family, start);
        let after = start + secs(15);
        assert_eq!(backoff.admit(&family, after), Admit::Go { probe: true });
        // A burst behind it fails fast while the probe is out.
        for _ in 0..5 {
            assert!(matches!(backoff.admit(&family, after), Admit::Wait { .. }));
        }
        // The probe times out: a longer window, and the next probe waits for it.
        assert_eq!(backoff.record(&family, after, Outcome::Timeout, true), Some(Change::Extended(secs(30))));
        assert_eq!(backoff.admit(&family, after + secs(29)), Admit::Wait { retry_after: secs(1) });
        assert_eq!(backoff.admit(&family, after + secs(30)), Admit::Go { probe: true });
    }

    #[test]
    fn an_answer_after_the_window_resets() {
        let mut backoff = Backoff::default();
        let family = Family::AppService;
        let start = Instant::now();
        time_out(&mut backoff, &family, start);
        time_out(&mut backoff, &family, start + secs(15));
        let later = start + secs(45);
        assert_eq!(backoff.admit(&family, later), Admit::Go { probe: true });
        assert_eq!(backoff.record(&family, later, Outcome::Answered, true), Some(Change::Left));
        assert_eq!(backoff.admit(&family, later), Admit::Go { probe: false });
        // The next timeout starts from the base window again.
        assert_eq!(time_out(&mut backoff, &family, later), Some(Change::Entered(secs(15))));
    }

    #[test]
    fn a_refusal_is_an_answer_and_never_backs_off() {
        let mut backoff = Backoff::default();
        let family = Family::AppService;
        let now = Instant::now();
        let refused: Result<(), Failure> = Err(("refused", "no".into()));
        assert_eq!(Outcome::of(&refused), Outcome::Answered);
        assert_eq!(backoff.record(&family, now, Outcome::of(&refused), false), None);
        assert_eq!(backoff.admit(&family, now), Admit::Go { probe: false });
        // After a timeout, a refusal on the probe also ends the backoff.
        time_out(&mut backoff, &family, now);
        let probe_at = now + secs(15);
        assert_eq!(backoff.admit(&family, probe_at), Admit::Go { probe: true });
        assert_eq!(backoff.record(&family, probe_at, Outcome::of(&refused), true), Some(Change::Left));
    }

    #[test]
    fn a_link_failure_is_not_a_timeout_and_frees_the_probe() {
        let mut backoff = Backoff::default();
        let family = Family::Pasteboard;
        let now = Instant::now();
        let unavailable: Result<(), Failure> = Err(("unavailable", "link".into()));
        assert_eq!(backoff.record(&family, now, Outcome::of(&unavailable), false), None);
        assert_eq!(backoff.admit(&family, now), Admit::Go { probe: false });
        time_out(&mut backoff, &family, now);
        let probe_at = now + secs(15);
        assert_eq!(backoff.admit(&family, probe_at), Admit::Go { probe: true });
        assert_eq!(backoff.record(&family, probe_at, Outcome::Inconclusive, true), None);
        // Probe released without a verdict: the next call is the new probe.
        assert_eq!(backoff.admit(&family, probe_at), Admit::Go { probe: true });
    }

    #[test]
    fn a_straggler_timeout_inside_the_window_does_not_extend_it() {
        let mut backoff = Backoff::default();
        let family = Family::AppService;
        let start = Instant::now();
        time_out(&mut backoff, &family, start);
        assert_eq!(backoff.record(&family, start + secs(2), Outcome::Timeout, false), None);
        assert_eq!(backoff.admit(&family, start + secs(15)), Admit::Go { probe: true });
    }

    #[test]
    fn families_are_independent() {
        let mut backoff = Backoff::default();
        let now = Instant::now();
        time_out(&mut backoff, &Family::AppService, now);
        assert!(matches!(backoff.admit(&Family::AppService, now), Admit::Wait { .. }));
        assert_eq!(backoff.admit(&Family::InstallationProxy, now), Admit::Go { probe: false });
        assert_eq!(backoff.admit(&Family::Named("x".into()), now), Admit::Go { probe: false });
    }

    #[test]
    fn the_fail_fast_failure_says_what_happens() {
        let (kind, message) = fail_fast(&Family::AppService, Duration::from_millis(14_200));
        assert_eq!(kind, "backoff");
        assert!(message.contains("appservice") && message.contains("15s"), "{message}");
    }

    #[test]
    fn generic_service_names_map_to_their_family() {
        assert_eq!(Family::of_service("com.apple.coredevice.appservice"), Family::AppService);
        assert_eq!(Family::of_service("com.apple.coredevice.fileservice.control"), Family::FileService);
        assert_eq!(Family::of_service("com.apple.coredevice.deviceinfo"), Family::Named("com.apple.coredevice.deviceinfo".into()));
    }
}
