//! Change and settle detection over the semantic and visual signals.

use std::future::Future;
use std::sync::Arc;

use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use super::*;
use crate::perception::{PerceptionReadiness, PerceptionSnapshot};
use crate::session::SessionComponentFailure;
use crate::stream::{VisualObservation, VisualObservationReference};

pub(crate) static LOG: Logger = Logger::new(Area::Runtime, "synchronization");

/// What one read of the signals saw.
#[derive(Debug, Clone, Default)]
pub struct ObservationSet {
    pub semantic: Option<Arc<PerceptionSnapshot>>,
    pub visual: Option<VisualObservation>,
}

/// A wait over the signals: where it starts from and until when it runs.
#[derive(Debug, Clone)]
pub struct SignalWait {
    pub policy: InputCompletionPolicy,
    pub semantic_baseline: Option<Arc<PerceptionSnapshot>>,
    pub semantic_baseline_reference: Option<ObservationReference>,
    pub visual_baseline: Option<VisualObservation>,
    pub visual_baseline_reference: Option<VisualObservationReference>,
    pub deadline: u64,
    /// Home and the app switcher exist to take the app out of the foreground.
    pub expects_application_to_leave: bool,
    /// `false` is for an explicit settled wait with no caller baseline: the caller did not cause
    /// anything, so a screen that is already still is the answer. The quiet window then runs from
    /// the start, and any change restarts it.
    pub requires_change: bool,
}

impl SignalWait {
    pub fn new(policy: InputCompletionPolicy, deadline: u64) -> Self {
        Self {
            policy,
            semantic_baseline: None,
            semantic_baseline_reference: None,
            visual_baseline: None,
            visual_baseline_reference: None,
            deadline,
            expects_application_to_leave: false,
            requires_change: true,
        }
    }
}

/// What the loop has seen so far.
struct Progress {
    started_at: u64,
    observation_count: usize,
    last_semantic: Option<Arc<PerceptionSnapshot>>,
    last_visual: Option<VisualObservation>,
    first_change_at: Option<u64>,
}

/// How a wait ended.
struct Ending {
    terminal: SynchronizationTerminal,
    finished_at: u64,
    failure_code: Option<TrailErrorCode>,
    failure_contained: bool,
}

impl Ending {
    fn at(terminal: SynchronizationTerminal, finished_at: u64) -> Self {
        Self {
            terminal,
            finished_at,
            failure_code: None,
            failure_contained: false,
        }
    }

    /// A deadline reached after only transient read failures reports the last one: the wait ended
    /// for time, the screen never became readable. It spares the Session.
    fn timed_out(finished_at: u64, last_read_error: Option<TrailErrorCode>) -> Self {
        Self {
            terminal: SynchronizationTerminal::TimedOut,
            finished_at,
            failure_code: last_read_error,
            failure_contained: last_read_error.is_some(),
        }
    }
}

fn result(wait: &SignalWait, progress: Progress, ending: Ending) -> SynchronizationResult {
    let started_at = progress.started_at;
    let since_start = |at: u64| at.saturating_sub(started_at);
    let baseline = wait.semantic_baseline_reference.clone().or_else(|| {
        wait.semantic_baseline
            .as_ref()
            .map(|snapshot| snapshot.reference())
    });
    let visual_baseline = wait.visual_baseline_reference.clone().or_else(|| {
        wait.visual_baseline
            .as_ref()
            .map(|observation| observation.reference.clone())
    });
    SynchronizationResult {
        mode: wait.policy.mode,
        signal: wait.policy.signal,
        terminal: ending.terminal,
        changed: progress.first_change_at.is_some(),
        observation_count: progress.observation_count,
        baseline,
        terminal_snapshot: progress.last_semantic,
        visual_baseline,
        terminal_visual_observation: progress.last_visual,
        timing: SynchronizationTiming {
            first_change_nanoseconds: progress.first_change_at.map(since_start),
            // Without a change (a settled wait with no baseline) the quiet ran from the start.
            settle_nanoseconds: (ending.terminal == SynchronizationTerminal::Settled).then(|| {
                ending
                    .finished_at
                    .saturating_sub(progress.first_change_at.unwrap_or(started_at))
            }),
            total_nanoseconds: since_start(ending.finished_at),
        },
        failure_code: ending.failure_code,
        failure_contained: ending.failure_contained,
        element: None,
    }
}

fn visual_changed(
    current: Option<&VisualObservation>,
    baseline: Option<&VisualObservation>,
    threshold: u16,
) -> bool {
    current
        .zip(baseline)
        .is_some_and(|(current, baseline)| current.difference_permille(baseline) >= threshold)
}

fn fingerprint(snapshot: Option<&Arc<PerceptionSnapshot>>) -> Option<&str> {
    snapshot.map(|s| s.semantic_fingerprint.as_str())
}

pub struct SynchronizationEngine;

impl SynchronizationEngine {
    /// `observe_signals` for a semantic-only policy.
    pub async fn observe<C, F>(
        policy: InputCompletionPolicy,
        baseline: Arc<PerceptionSnapshot>,
        baseline_reference: Option<ObservationReference>,
        deadline: u64,
        clock: &dyn RuntimeClock,
        capture: C,
    ) -> SynchronizationResult
    where
        C: Fn() -> F,
        F: Future<Output = TrailResult<Arc<PerceptionSnapshot>>>,
    {
        assert!(
            policy.signal == SynchronizationSignal::Semantic,
            "observe takes a semantic policy"
        );
        let wait = SignalWait {
            semantic_baseline: Some(baseline),
            semantic_baseline_reference: baseline_reference,
            ..SignalWait::new(policy, deadline)
        };
        Self::observe_signals(wait, clock, || {
            let capture = capture();
            async move {
                Ok(ObservationSet {
                    semantic: Some(capture.await?),
                    visual: None,
                })
            }
        })
        .await
    }

    /// Reads the signals until they change (`change`) or change and then stay quiet (`settled`),
    /// the deadline passes, or a read fails. Panics when the policy and the baselines disagree.
    pub async fn observe_signals<C, F>(
        wait: SignalWait,
        clock: &dyn RuntimeClock,
        capture: C,
    ) -> SynchronizationResult
    where
        C: Fn() -> F,
        F: Future<Output = TrailResult<ObservationSet>>,
    {
        let policy = &wait.policy;
        let semantic = includes_semantic(policy.signal);
        let visual = includes_visual(policy.signal);
        let requires_change = wait.requires_change;
        assert!(
            policy.mode != SynchronizationMode::Dispatch,
            "a dispatch completion observes nothing"
        );
        assert!(
            requires_change || policy.mode == SynchronizationMode::Settled,
            "only a settled wait may end without a change"
        );
        assert!(
            !semantic || wait.semantic_baseline.is_some(),
            "a semantic wait needs its baseline"
        );
        assert!(
            !visual || wait.visual_baseline.is_some(),
            "a visual wait needs its baseline"
        );

        let started_at = clock.now();
        let mut progress = Progress {
            started_at,
            observation_count: 0,
            last_semantic: wait.semantic_baseline.clone(),
            last_visual: wait.visual_baseline.clone(),
            first_change_at: None,
        };
        // The last transient read failure; reported when the deadline ends the wait.
        let mut last_read_error: Option<TrailErrorCode> = None;
        // How long the last read took. The read that can end the wait is started that much (less a
        // margin) before the quiet window closes, so it returns as the window closes instead of one
        // whole read later.
        let mut last_read_nanoseconds;
        let mut semantic_stable_since = (!requires_change && semantic).then_some(started_at);
        let mut visual_stable_since = (!requires_change && visual).then_some(started_at);
        let poll = policy.poll_interval_nanoseconds();
        let quiet_window = policy.quiet_window_nanoseconds();
        let deadline = wait.deadline;

        loop {
            // A wait that loops without sleeping must still be cancellable.
            tokio::task::yield_now().await;
            if clock.now() >= deadline {
                let ending = Ending::timed_out(clock.now(), last_read_error);
                return result(&wait, progress, ending);
            }

            let read_started_at = clock.now();
            let observation = match capture().await {
                Ok(observation) => observation,
                // The read outlived its own deadline while the Runner keeps finishing it: an app in
                // a screen transition answers every accessibility call slowly. Nothing failed and
                // nothing was torn down; the screen was just too busy to read, which is not quiet.
                // Restart the quiet window and read again (the next read waits its turn behind the
                // late one). The policy deadline still bounds the whole wait.
                Err(error) if error.is_abandoned_runner_read() && clock.now() < deadline => {
                    LOG.debug(
                        "synchronization_read_abandoned",
                        &[
                            ("mode", LogValue::public(policy.mode.as_str())),
                            ("code", LogValue::public(error.code)),
                        ],
                    );
                    let now = clock.now();
                    semantic_stable_since = semantic_stable_since.map(|_| now);
                    visual_stable_since = visual_stable_since.map(|_| now);
                    continue;
                }
                // A screen being read while it transitions (stale accessibility root, Runner
                // restarting, bridge hiccup) fails with a retryable error. A wait exists for an
                // unstable screen, so it keeps polling; the deadline still bounds it and reports the
                // last error. The quiet window restarts: nothing was read.
                Err(error) if error.is_transient_read_failure() && clock.now() < deadline => {
                    LOG.debug(
                        "synchronization_read_transient",
                        &[
                            ("mode", LogValue::public(policy.mode.as_str())),
                            ("code", LogValue::public(error.code)),
                        ],
                    );
                    last_read_error = Some(error.code);
                    let now = clock.now();
                    semantic_stable_since = semantic_stable_since.map(|_| now);
                    visual_stable_since = visual_stable_since.map(|_| now);
                    let wake = deadline.min(now.saturating_add(poll));
                    if wake > now {
                        clock.sleep_until(wake).await;
                    }
                    continue;
                }
                Err(error) if error.code == TrailErrorCode::Timeout && clock.now() >= deadline => {
                    let ending = Ending::timed_out(clock.now(), last_read_error);
                    return result(&wait, progress, ending);
                }
                // Home and the app switcher exist to take the app out of the foreground: its leaving
                // is the change, and nothing is left in it to settle. Any other action keeps this a
                // failure, since an app that vanishes may have crashed.
                Err(error)
                    if error.code == TrailErrorCode::ApplicationNotForeground
                        && wait.expects_application_to_leave =>
                {
                    let now = clock.now();
                    let terminal = if policy.mode == SynchronizationMode::Change {
                        SynchronizationTerminal::Changed
                    } else {
                        SynchronizationTerminal::Settled
                    };
                    progress.first_change_at.get_or_insert(now);
                    return result(&wait, progress, Ending::at(terminal, now));
                }
                Err(error) => return failed(&wait, progress, &error, clock.now()),
            };

            let now = clock.now();
            last_read_nanoseconds = now.saturating_sub(read_started_at);
            if now >= deadline {
                let ending = Ending::timed_out(now, last_read_error);
                return result(&wait, progress, ending);
            }
            progress.observation_count += 1;

            let semantic_transition = semantic
                && fingerprint(observation.semantic.as_ref())
                    != fingerprint(progress.last_semantic.as_ref());
            let threshold = policy.visual_difference_threshold_permille;
            let visual_transition = visual
                && visual_changed(
                    observation.visual.as_ref(),
                    progress.last_visual.as_ref(),
                    threshold,
                );
            if semantic_transition
                && (progress.first_change_at.is_some() || !requires_change)
                && let Some(previous) = &progress.last_semantic
                && let Some(current) = &observation.semantic
            {
                // Why the quiet window restarts: a spring's tail moving an element a point restarts
                // it exactly like a new screen does.
                let shape = SemanticTransitionShape::between(previous, current);
                let since_start = clock.now().saturating_sub(started_at) / 1_000_000;
                LOG.debug(
                    "synchronization_semantic_restart",
                    &[
                        ("structural", LogValue::private(shape.structural)),
                        (
                            "maxMovePt",
                            LogValue::private(format_args!("{:.1}", shape.maximum_displacement)),
                        ),
                        ("moved", LogValue::private(shape.moved_count)),
                        ("elements", LogValue::private(current.elements.len())),
                        ("sinceStartMs", LogValue::private(since_start)),
                    ],
                );
            }
            if let Some(snapshot) = observation.semantic {
                progress.last_semantic = Some(snapshot);
            }
            if let Some(visual) = observation.visual {
                progress.last_visual = Some(visual);
            }

            let changed_now = (semantic
                && fingerprint(progress.last_semantic.as_ref())
                    != fingerprint(wait.semantic_baseline.as_ref()))
                || (visual
                    && visual_changed(
                        progress.last_visual.as_ref(),
                        wait.visual_baseline.as_ref(),
                        threshold,
                    ));

            if changed_now && progress.first_change_at.is_none() {
                progress.first_change_at = Some(now);
                if semantic {
                    semantic_stable_since = Some(now);
                }
                if visual {
                    visual_stable_since = Some(now);
                }
            } else if progress.first_change_at.is_some() || !requires_change {
                if semantic {
                    semantic_stable_since = if semantic_transition {
                        Some(now)
                    } else {
                        semantic_stable_since.or(Some(now))
                    };
                }
                if visual {
                    visual_stable_since = if visual_transition {
                        Some(now)
                    } else {
                        visual_stable_since.or(Some(now))
                    };
                }
            }

            if changed_now && policy.mode == SynchronizationMode::Change {
                let ending = Ending::at(SynchronizationTerminal::Changed, now);
                return result(&wait, progress, ending);
            }

            let may_settle = progress.first_change_at.is_some() || !requires_change;
            // A screen still arriving (loading, blank, two screens in a push) is not settled,
            // however still it holds: its quiet window starts once it reads `ready`. The ceiling
            // stays the policy's timeout, which then answers `timedOut` with that screen.
            if semantic
                && may_settle
                && progress
                    .last_semantic
                    .as_ref()
                    .is_some_and(|s| s.readiness != PerceptionReadiness::Ready)
            {
                semantic_stable_since = Some(now);
            }
            let is_quiet = |watched: bool, since: Option<u64>| {
                !watched || since.is_some_and(|s| now.saturating_sub(s) >= quiet_window)
            };
            if may_settle
                && is_quiet(semantic, semantic_stable_since)
                && is_quiet(visual, visual_stable_since)
            {
                let ending = Ending::at(SynchronizationTerminal::Settled, now);
                return result(&wait, progress, ending);
            }

            let next_poll = now.saturating_add(poll);
            // A read is judged when it returns, so the one that may close the quiet window starts
            // early by most of what the last read took (measured: a read that started as the window
            // closed ended the wait one read, ~150 ms, late).
            let read_lead = last_read_nanoseconds / 5 * 4;
            let closes_at = |since: Option<u64>| {
                since
                    .map(|s| s.saturating_add(quiet_window))
                    .filter(|&at| at > now)
                    .unwrap_or(u64::MAX)
            };
            let quiet_deadline =
                closes_at(semantic_stable_since).min(closes_at(visual_stable_since));
            let lead_start = quiet_deadline.saturating_sub(read_lead);
            // The early read already ran and came back before the window closed (a faster read than
            // the last): the next one waits for the window itself, never back to back.
            let closing_read = if quiet_deadline == u64::MAX || lead_start <= now {
                quiet_deadline
            } else {
                lead_start
            };
            let wake = deadline.min(next_poll).min(closing_read);
            if wake > now {
                clock.sleep_until(wake).await;
            }
        }
    }
}

fn failed(
    wait: &SignalWait,
    progress: Progress,
    error: &TrailError,
    now: u64,
) -> SynchronizationResult {
    LOG.debug(
        "synchronization_observation_failed",
        &[
            ("mode", LogValue::public(wait.policy.mode.as_str())),
            ("code", LogValue::public(error.code)),
        ],
    );
    let ending = Ending {
        terminal: SynchronizationTerminal::Failed,
        finished_at: now,
        failure_code: Some(error.code),
        failure_contained: error.spares_session(),
    };
    result(wait, progress, ending)
}
