//! The element wait loop.

use std::future::Future;
use std::sync::Arc;

use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use super::synchronization_engine::LOG;
use super::*;
use crate::input::{ElementMatchKind, GroundedElement, ambiguous_tolerant_match};
use crate::perception::{PerceptionProjection, PerceptionSnapshot};
use crate::screen::ScreenRect;
use crate::session::SessionComponentFailure;

/// One read of the element, and the Perception snapshot it came from when it came from one.
#[derive(Debug, Clone)]
pub struct ElementRead {
    pub sighting: ElementSighting,
    pub snapshot: Option<Arc<PerceptionSnapshot>>,
}

impl ElementRead {
    /// The omitted part of the tree could contain the requested match, even if all the candidates
    /// that were seen are offscreen.
    pub fn inconclusive_miss(&self) -> bool {
        let partial = self.snapshot.as_ref().is_some_and(|s| {
            s.truncated || s.omitted_element_count > 0 || s.projection != PerceptionProjection::Canonical
        });
        partial
            && (self.sighting.selection == ElementSightingSelection::NotFound
                || self.sighting.on_screen_candidate_count == 0)
    }
}

#[derive(Debug, Clone)]
pub struct ElementWaitRun {
    pub terminal: SynchronizationTerminal,
    /// Absent only when no read completed before the deadline or a failure.
    pub outcome: Option<ElementWaitOutcome>,
    pub last_snapshot: Option<Arc<PerceptionSnapshot>>,
    pub observation_count: usize,
    /// The element's state changed at least once during the wait.
    pub state_changed: bool,
    pub total_nanoseconds: u64,
    pub failure_code: Option<TrailErrorCode>,
    pub failure_contained: bool,
    /// A deadline reached after read failures reports the last transient one.
    pub last_read_error: Option<TrailErrorCode>,
}

impl ElementWaitRun {
    fn finish(
        mut self,
        terminal: SynchronizationTerminal,
        started_at: u64,
        finished_at: u64,
        failure: Option<&TrailError>,
    ) -> Self {
        self.terminal = terminal;
        self.total_nanoseconds = finished_at.saturating_sub(started_at);
        self.failure_code = failure.map(|e| e.code);
        self.failure_contained = failure.is_some_and(SessionComponentFailure::spares_session);
        if failure.is_some() || terminal != SynchronizationTerminal::TimedOut {
            self.last_read_error = None;
        }
        self
    }
}

/// When a coverage probe started at `now` is given up. Only the first probe that runs out is dropped
/// early, and only while a later poll (its interval, a read and a probe) still fits before the
/// deadline. Every other probe gets the longer limit: a slow device, or a read that came back late,
/// is not left unconfirmed by the short one, and a held hit-test still never stalls the wait.
fn coverage_probe_deadline(now: u64, deadline: u64, poll: u64, timed_out: bool) -> u64 {
    let short = now.saturating_add(SynchronizationEngine::COVERAGE_PROBE_NANOSECONDS);
    let later_poll_fits =
        short.saturating_add(poll).saturating_add(SynchronizationEngine::COVERAGE_PROBE_NANOSECONDS) <= deadline;
    if timed_out || !later_poll_fits {
        now.saturating_add(SynchronizationEngine::COVERAGE_PROBE_LIMIT_NANOSECONDS)
    } else {
        short
    }
}

async fn sleep_until_next_poll(clock: &dyn RuntimeClock, poll: u64, deadline: u64, now: u64) {
    let wake = deadline.min(now.saturating_add(poll));
    if wake > now {
        clock.sleep_until(wake).await;
    }
}

impl SynchronizationEngine {
    /// How long the first coverage probe of an element wait may take while a later poll still fits
    /// before the deadline. A hit-test answers in a few milliseconds; one held longer is dropped
    /// and probed again at the next poll.
    pub const COVERAGE_PROBE_NANOSECONDS: u64 = 1_000_000_000;
    /// How long any other coverage probe may take: a hit-test held longer leaves the target
    /// unconfirmed, and the wait reads and probes again while it has time.
    pub const COVERAGE_PROBE_LIMIT_NANOSECONDS: u64 = 5_000_000_000;

    /// The element wait: reads the queried element until the condition holds, the deadline passes,
    /// or a read fails. Same clock, deadline, polling and failure rules as `observe_signals`, with
    /// an element condition in place of a fingerprint comparison.
    ///
    /// Ambiguity ends the wait at once for every condition but `disappears`: the tap would refuse
    /// the same query, and waiting does not make a query less ambiguous.
    pub async fn observe_element<R, RF, P, PF>(
        condition: &ElementWaitCondition,
        policy: &InputCompletionPolicy,
        deadline: u64,
        clock: &dyn RuntimeClock,
        read: R,
        probe_coverage: P,
    ) -> ElementWaitRun
    where
        R: Fn() -> RF,
        RF: Future<Output = TrailResult<ElementRead>>,
        P: Fn(GroundedElement) -> PF,
        PF: Future<Output = TrailResult<Option<ElementCoverage>>>,
    {
        use SynchronizationTerminal as Terminal;
        let started_at = clock.now();
        let poll = policy.poll_interval_nanoseconds();
        let until = condition.until.as_str();
        let mut run = ElementWaitRun {
            terminal: Terminal::TimedOut,
            outcome: None,
            last_snapshot: None,
            observation_count: 0,
            state_changed: false,
            total_nanoseconds: 0,
            failure_code: None,
            failure_contained: false,
            last_read_error: None,
        };
        let mut previous_frame: Option<ScreenRect> = None;
        let mut first_state: Option<ElementWaitState> = None;
        let mut probe_timed_out = false;

        loop {
            // A wait that loops without sleeping must still be cancellable.
            tokio::task::yield_now().await;
            if clock.now() >= deadline {
                return run.finish(Terminal::TimedOut, started_at, clock.now(), None);
            }

            let read_result = read().await.and_then(|current| {
                if !current.inconclusive_miss() {
                    return Ok(current);
                }
                run.last_snapshot = current.snapshot;
                Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "An incomplete screen read cannot rule out a matching element.",
                )
                .retryable(true))
            });
            let current = match read_result {
                Ok(current) => current,
                Err(error) if error.code == TrailErrorCode::Timeout && clock.now() >= deadline => {
                    run.last_read_error = Some(error.code);
                    return run.finish(Terminal::TimedOut, started_at, clock.now(), None);
                }
                // The read outlived its own deadline but the Runner is still finishing it (a screen
                // in transition answers slowly): nothing failed, the screen is just not readable
                // yet. The next read waits its turn behind the late one.
                Err(error) if error.is_abandoned_runner_read() => {
                    run.last_read_error = Some(error.code);
                    previous_frame = None;
                    LOG.debug(
                        "element_wait_read_abandoned",
                        &[("until", LogValue::public(until)), ("code", LogValue::public(error.code))],
                    );
                    continue;
                }
                // Retryable read failure (stale accessibility root right after a launch, Runner
                // restarting, bridge hiccup): the screen is not readable yet, which is what this
                // wait waits through. Poll again until the deadline, which reports the last error.
                Err(error) if error.is_transient_read_failure() => {
                    LOG.debug(
                        "element_wait_read_transient",
                        &[("until", LogValue::public(until)), ("code", LogValue::public(error.code))],
                    );
                    run.last_read_error = Some(error.code);
                    previous_frame = None;
                    sleep_until_next_poll(clock, poll, deadline, clock.now()).await;
                    continue;
                }
                // A mutation (someone's tap) ran during the read: the read says nothing about the
                // element, and the screen changing is what this wait waits through. Read again at
                // the next poll.
                Err(error) if error.code == TrailErrorCode::ObservationStale => {
                    run.last_read_error = Some(error.code);
                    previous_frame = None;
                    LOG.debug(
                        "element_wait_read_stale",
                        &[
                            ("until", LogValue::public(until)),
                            ("reason", LogValue::private(error.detail_value("reason").unwrap_or("unknown"))),
                        ],
                    );
                    sleep_until_next_poll(clock, poll, deadline, clock.now()).await;
                    continue;
                }
                Err(error) => {
                    return run.finish(Terminal::Failed, started_at, clock.now(), Some(&error));
                }
            };

            // A read that started in time and came back late still counts: on a loaded device one
            // read can take longer than the rest of the wait, and it is the freshest answer there
            // is. No other read starts after it (the loop's guard).
            run.observation_count += 1;
            run.last_read_error = None;
            if let Some(snapshot) = current.snapshot {
                run.last_snapshot = Some(snapshot);
            }

            let sighting = current.sighting;
            let mut verdict = ElementWaitEvaluator::evaluate(&sighting, condition, previous_frame.as_ref());
            if verdict.state == ElementWaitState::Moving && previous_frame.is_none() {
                // One sighting has nothing to be compared with: the element is there, not yet proven
                // steady, and nothing says it moves.
                verdict.state = ElementWaitState::Present;
            }
            previous_frame = sighting.element().filter(|e| e.on_screen).and_then(|e| e.frame_in_screen_points);

            let mut covered_by = None;
            if verdict.needs_coverage
                && let Some(cause) = &sighting.tree_covered_by
            {
                // The tap's own tree rule already refuses: something that acts is drawn on top.
                let covered = ElementCoverage::Covered { cause: cause.clone() };
                (verdict, covered_by) = ElementWaitEvaluator::applying(Some(&covered), verdict);
            } else if verdict.needs_coverage
                && let Some(grounding) = &sighting.grounding
            {
                let probe_deadline = coverage_probe_deadline(clock.now(), deadline, poll, probe_timed_out);
                let probed = tokio::select! {
                    biased;
                    probed = probe_coverage((**grounding).clone()) => Some(probed),
                    () = clock.sleep_until(probe_deadline) => None,
                };
                match probed {
                    // A probe the platform holds (iOS answers a hit-test late while the app brings
                    // up a keyboard) neither confirms nor refutes the target: it stays unconfirmed
                    // and the next poll reads and probes again.
                    None => {
                        probe_timed_out = true;
                        LOG.debug("element_wait_coverage_timed_out", &[("until", LogValue::public(until))]);
                        (verdict, covered_by) =
                            ElementWaitEvaluator::applying(Some(&ElementCoverage::Unconfirmed), verdict);
                    }
                    Some(Ok(coverage)) => {
                        if coverage.is_none() {
                            LOG.debug(
                                "element_wait_coverage_unknown",
                                &[
                                    ("until", LogValue::public(until)),
                                    ("reason", LogValue::public("surface_cannot_hit_test")),
                                ],
                            );
                        }
                        (verdict, covered_by) = ElementWaitEvaluator::applying(coverage.as_ref(), verdict);
                    }
                    // Best effort: an unanswered probe is not proof that something covers the
                    // element. Logged so a wrong `actionable` is traceable.
                    Some(Err(error)) => LOG.debug(
                        "element_wait_coverage_failed",
                        &[("until", LogValue::public(until)), ("error", LogValue::public(error.code))],
                    ),
                }
            }

            let system_owner = (verdict.state == ElementWaitState::SystemOverlay)
                .then(|| sighting.system_overlay_owner.clone())
                .flatten();
            let candidate_count = sighting.candidate_count();
            run.outcome = Some(ElementWaitOutcome {
                until: condition.until,
                satisfied: verdict.satisfied,
                state: verdict.state,
                matched_by: sighting.matched_by,
                text_matched_by: verdict.text_matched_by,
                candidate_count,
                element: sighting.element().cloned(),
                covered_by,
                system_owner,
            });
            match first_state {
                Some(first) => run.state_changed |= verdict.state != first,
                None => first_state = Some(verdict.state),
            }

            let now = clock.now();
            if verdict.satisfied {
                return run.finish(Terminal::Satisfied, started_at, now, None);
            }
            if verdict.state == ElementWaitState::Ambiguous {
                let error = if sighting.matched_by == Some(ElementMatchKind::Tolerant) {
                    ambiguous_tolerant_match(candidate_count, &[])
                } else {
                    TrailError::new(
                        TrailErrorCode::TargetAmbiguous,
                        "The element query matched more than one live element.",
                    )
                    .detail("candidateCount", candidate_count.to_string())
                };
                return run.finish(Terminal::Failed, started_at, now, Some(&error));
            }

            sleep_until_next_poll(clock, poll, deadline, now).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SECOND: u64 = 1_000_000_000;
    const POLL: u64 = 100_000_000;

    #[test]
    fn the_first_probe_with_room_for_another_poll_gets_the_short_limit() {
        assert_eq!(coverage_probe_deadline(0, 10 * SECOND, POLL, false), SECOND);
    }

    #[test]
    fn a_probe_after_one_ran_out_gets_the_long_limit() {
        assert_eq!(coverage_probe_deadline(0, 10 * SECOND, POLL, true), 5 * SECOND);
    }

    #[test]
    fn a_probe_with_no_room_for_another_poll_gets_the_long_limit() {
        // 2.05 s left: one second of probe, the poll and another second do not fit.
        assert_eq!(coverage_probe_deadline(0, 2_050_000_000, POLL, false), 5 * SECOND);
        // A read that came back at or past the deadline.
        assert_eq!(coverage_probe_deadline(1_300_000_000, SECOND, POLL, false), 6_300_000_000);
    }
}
