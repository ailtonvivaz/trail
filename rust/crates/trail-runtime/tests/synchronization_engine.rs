//! Change and settle detection.

use crate::support;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use support::*;
use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::*;

const APP: &str = "app.trail.fixture";
const MS: u64 = 1_000_000;
const SECOND: u64 = 1_000 * MS;

type Snapshot = Arc<PerceptionSnapshot>;

fn screen(id: &str, label: &str, checked: Option<bool>, spinner: bool) -> Snapshot {
    let application = node(0, None, PerceptionRole::Application, "Application", rect(0.0, 0.0, 100.0, 200.0));
    let (role, platform_role) = match (spinner, checked) {
        (true, _) => (PerceptionRole::ProgressIndicator, "ActivityIndicator"),
        (false, None) => (PerceptionRole::Text, "StaticText"),
        (false, Some(_)) => (PerceptionRole::Switch, "Switch"),
    };
    let mut element = node(1, Some(0), role, platform_role, rect(10.0, 10.0, 80.0, 20.0));
    element.label = Some(label.into());
    element.checkable = checked.map(|_| true);
    element.checked = checked;
    let observation = PlatformPerceptionObservation::new(APP, geometry(100.0, 200.0, 2.0), vec![application, element]);
    let request = PerceptionRequest::new(APP).unwrap();
    Arc::new(PerceptionSnapshotBuilder::build(observation, &request, provenance(id, 1)).unwrap())
}

fn snapshot(id: &str, label: &str) -> Snapshot {
    screen(id, label, None, false)
}

fn baseline() -> Snapshot {
    snapshot("baseline", "A")
}

fn visual(fill: u8, sequence: u64) -> VisualObservation {
    let geometry = ScreenGeometry::new(
        rect(0.0, 0.0, 100.0, 200.0),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap();
    let sample = PlatformVisualSample::new(
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        sequence,
        geometry,
        vec![fill; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap();
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap();
    VisualObservation::new(sample, device_id, "session", 1, 1)
}

fn policy(
    mode: SynchronizationMode,
    signal: SynchronizationSignal,
    timeout: u64,
    poll: u64,
    quiet: u64,
) -> InputCompletionPolicy {
    InputCompletionPolicy::new(InputCompletionPolicyFields {
        signal: Some(signal),
        timeout_milliseconds: Some(timeout),
        poll_interval_milliseconds: Some(poll),
        quiet_window_milliseconds: Some(quiet),
        ..InputCompletionPolicyFields::mode(mode)
    })
    .unwrap()
}

fn semantic(mode: SynchronizationMode, timeout: u64) -> InputCompletionPolicy {
    policy(mode, SynchronizationSignal::Semantic, timeout, 100, 200)
}

async fn observe(
    policy: InputCompletionPolicy,
    baseline: Snapshot,
    timeout: u64,
    script: Vec<Snapshot>,
) -> SynchronizationResult {
    let script = Script::new(script);
    SynchronizationEngine::observe(policy, baseline, None, timeout * MS, &AdvancingClock::default(), || {
        let next = script.next();
        async move { Ok(next) }
    })
    .await
}

async fn failing(error: TrailError) -> SynchronizationResult {
    SynchronizationEngine::observe(
        semantic(SynchronizationMode::Settled, 1_000),
        baseline(),
        None,
        SECOND,
        &AdvancingClock::default(),
        || {
            let error = error.clone();
            async move { Err::<Snapshot, _>(error) }
        },
    )
    .await
}

fn terminal_id(result: &SynchronizationResult) -> &str {
    &result.terminal_snapshot.as_ref().unwrap().snapshot_id
}

#[tokio::test]
async fn change_returns_the_first_semantically_different_observation() {
    let result = observe(
        semantic(SynchronizationMode::Change, 1_000),
        baseline(),
        1_000,
        vec![baseline(), snapshot("changed", "B")],
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Changed);
    assert!(result.changed);
    assert_eq!(result.observation_count, 2);
    assert_eq!(terminal_id(&result), "changed");
    assert_eq!(result.timing.first_change_nanoseconds, Some(100 * MS));
    assert_eq!(result.timing.settle_nanoseconds, None);
}

#[tokio::test]
async fn a_retryable_read_failure_keeps_a_settle_polling_and_the_deadline_reports_it() {
    let restarting = || TrailError::new(TrailErrorCode::RunnerUnavailable, "restarting").retryable(true);
    let changed = snapshot("changed", "B");
    let failures = AtomicUsize::new(2);
    let recovered = SynchronizationEngine::observe(
        semantic(SynchronizationMode::Settled, 1_000),
        baseline(),
        None,
        SECOND,
        &AdvancingClock::default(),
        || {
            let fail = failures.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1)).is_ok();
            let outcome: TrailResult<Snapshot> = if fail { Err(restarting()) } else { Ok(changed.clone()) };
            async move { outcome }
        },
    )
    .await;
    assert_eq!(recovered.terminal, SynchronizationTerminal::Settled);

    let exhausted = failing(restarting()).await;
    assert_eq!(exhausted.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(exhausted.failure_code, Some(TrailErrorCode::RunnerUnavailable));
    assert!(exhausted.failure_contained);

    let fatal = failing(TrailError::new(TrailErrorCode::ApplicationNotForeground, "gone")).await;
    assert_eq!(fatal.terminal, SynchronizationTerminal::Failed);
}

#[tokio::test]
async fn every_transition_resets_the_quiet_window_including_the_return_to_baseline() {
    let returned = snapshot("returned", "A");
    let result = observe(
        semantic(SynchronizationMode::Settled, 1_000),
        baseline(),
        1_000,
        vec![snapshot("changed", "B"), returned.clone(), returned.clone(), returned],
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert!(result.changed);
    assert_eq!(result.observation_count, 4);
    assert_eq!(result.terminal_snapshot.unwrap().semantic_fingerprint, baseline().semantic_fingerprint);
    assert_eq!(result.timing.total_nanoseconds, 300 * MS);
}

#[tokio::test]
async fn settled_requires_a_change_followed_by_a_quiet_window() {
    let terminal = snapshot("terminal", "C");
    let result = observe(
        semantic(SynchronizationMode::Settled, 1_000),
        baseline(),
        1_000,
        vec![snapshot("transient", "B"), terminal.clone(), terminal.clone(), terminal],
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert!(result.changed);
    assert_eq!(result.observation_count, 4);
    assert_eq!(terminal_id(&result), "terminal");
    assert_eq!(result.timing.total_nanoseconds, 300 * MS);
}

#[tokio::test]
async fn the_read_that_closes_the_quiet_window_starts_early_by_what_a_read_takes() {
    let changed = snapshot("changed", "B");
    let clock = AdvancingClock::default();
    // Every read takes 100 ms. The change is seen at 100 ms, so the window closes at 400 ms; a
    // read started at 400 ms would end the wait at 500 ms.
    let result = SynchronizationEngine::observe(
        policy(SynchronizationMode::Settled, SynchronizationSignal::Semantic, 2_000, 100, 300),
        baseline(),
        None,
        2 * SECOND,
        &clock,
        || {
            clock.advance(clock.now() + 100 * MS);
            let changed = changed.clone();
            async move { Ok(changed) }
        },
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert_eq!(result.observation_count, 3);
    assert_eq!(result.timing.first_change_nanoseconds, Some(100 * MS));
    assert_eq!(result.timing.total_nanoseconds, 420 * MS);
}

#[tokio::test]
async fn settled_waits_out_a_loading_screen_and_starts_its_quiet_window_on_ready() {
    let loading = screen("loading", "In progress", None, true);
    let done = snapshot("done", "Done");
    assert_eq!(loading.readiness, PerceptionReadiness::Loading);
    assert_eq!(done.readiness, PerceptionReadiness::Ready);
    let settled = semantic(SynchronizationMode::Settled, 2_000);

    // A still loading screen would have settled at 300 ms; it waits for ready instead.
    let mut script = vec![loading.clone(); 5];
    script.extend(vec![done; 3]);
    let result = observe(settled.clone(), baseline(), 2_000, script).await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert_eq!(terminal_id(&result), "done");

    // Never ready: the ceiling answers timedOut, changed, with the loading screen to read.
    let ceiling = observe(settled, baseline(), 2_000, vec![loading.clone()]).await;
    assert_eq!(ceiling.terminal, SynchronizationTerminal::TimedOut);
    assert!(ceiling.changed);
    assert_eq!(ceiling.terminal_snapshot.map(|s| s.readiness), Some(PerceptionReadiness::Loading));

    // `change` ignores readiness: the first difference is the answer.
    let change = InputCompletionPolicy::new(InputCompletionPolicyFields {
        timeout_milliseconds: Some(2_000),
        ..InputCompletionPolicyFields::mode(SynchronizationMode::Change)
    })
    .unwrap();
    let change = observe(change, baseline(), 2_000, vec![loading]).await;
    assert_eq!(change.terminal, SynchronizationTerminal::Changed);
}

#[tokio::test]
async fn timeout_is_data_and_keeps_the_last_observation() {
    let same = snapshot("same", "A");
    let result = observe(semantic(SynchronizationMode::Settled, 250), baseline(), 250, vec![same]).await;
    assert_eq!(result.terminal, SynchronizationTerminal::TimedOut);
    assert!(!result.changed);
    assert_eq!(result.observation_count, 3);
    assert_eq!(terminal_id(&result), "same");
    assert_eq!(result.timing.total_nanoseconds, 250 * MS);
}

#[tokio::test]
async fn patience_ends_a_wait_whose_screen_never_changes_and_leaves_a_changing_one_alone() {
    let settle = async |patience, script| {
        let script = Script::new(script);
        let mut wait = SignalWait::new(semantic(SynchronizationMode::Settled, 1_000), SECOND);
        wait.semantic_baseline = Some(baseline());
        wait.unchanged_patience = Some(patience);
        SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || {
            let semantic = script.next();
            async move { Ok(ObservationSet { semantic: Some(semantic), visual: None }) }
        })
        .await
    };
    let unmoved = settle(300 * MS, vec![baseline()]).await;
    assert_eq!(unmoved.terminal, SynchronizationTerminal::TimedOut);
    assert!(!unmoved.changed);
    assert_eq!(unmoved.timing.total_nanoseconds, 300 * MS);
    assert!(unmoved.snapshot_after_settling().is_some());

    let impatient = settle(0, vec![baseline()]).await;
    assert_eq!(impatient.observation_count, 2);

    let moved = settle(300 * MS, vec![baseline(), baseline(), snapshot("moved", "B")]).await;
    assert_eq!(moved.terminal, SynchronizationTerminal::Settled);
    assert_eq!(moved.timing.total_nanoseconds, 400 * MS);
}

#[tokio::test]
async fn an_observation_completed_at_the_deadline_cannot_satisfy_change() {
    let changed = snapshot("late-change", "B");
    let clock = AdvancingClock::default();
    let result = SynchronizationEngine::observe(
        policy(SynchronizationMode::Change, SynchronizationSignal::Semantic, 100, 10, 20),
        baseline(),
        None,
        100 * MS,
        &clock,
        || {
            clock.advance(100 * MS);
            let changed = changed.clone();
            async move { Ok(changed) }
        },
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::TimedOut);
    assert!(!result.changed);
    assert_eq!(result.observation_count, 0);
    assert_eq!(terminal_id(&result), "baseline");
    assert!(result.snapshot_after_settling().is_none());
    assert_eq!(result.timing.total_nanoseconds, 100 * MS);
}

#[test]
fn policies_reject_unbounded_and_incoherent_timings() {
    let make = |mode, timeout, poll, quiet| {
        InputCompletionPolicy::new(InputCompletionPolicyFields {
            timeout_milliseconds: Some(timeout),
            poll_interval_milliseconds: poll,
            quiet_window_milliseconds: quiet,
            ..InputCompletionPolicyFields::mode(mode)
        })
    };
    assert!(make(SynchronizationMode::Change, 0, None, None).is_err());
    assert!(make(SynchronizationMode::Settled, 100, Some(200), Some(50)).is_err());
    assert!(
        SynchronizationWaitRequest::new(Some(APP.into()), InputCompletionPolicy::dispatch(), None, None, None).is_err()
    );
}

#[tokio::test]
async fn visual_change_detects_pixels_without_semantic_evidence() {
    let first = visual(0, 1);
    let changed = visual(255, 2);
    let script = Script::new([first.clone(), changed.clone()]);
    let mut wait =
        SignalWait::new(policy(SynchronizationMode::Change, SynchronizationSignal::Visual, 1_000, 100, 200), SECOND);
    wait.visual_baseline = Some(first);
    let result = SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || {
        let visual = script.next();
        async move { Ok(ObservationSet { semantic: None, visual: Some(visual) }) }
    })
    .await;
    assert_eq!(result.signal, SynchronizationSignal::Visual);
    assert_eq!(result.terminal, SynchronizationTerminal::Changed);
    assert!(result.baseline.is_none());
    assert!(result.terminal_snapshot.is_none());
    assert_eq!(result.terminal_visual_observation.unwrap().fingerprint(), changed.fingerprint());
}

#[tokio::test]
async fn a_change_that_came_and_went_leaves_no_visual_difference() {
    for (ended_on, remains) in [(0, false), (255, true)] {
        let script = Script::new([visual(128, 2), visual(ended_on, 3)]);
        let mut wait = SignalWait::new(
            policy(SynchronizationMode::Settled, SynchronizationSignal::Visual, 1_000, 100, 200),
            SECOND,
        );
        wait.visual_baseline = Some(visual(0, 1));
        let result = SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || {
            let visual = script.next();
            async move { Ok(ObservationSet { semantic: None, visual: Some(visual) }) }
        })
        .await;
        assert_eq!(result.terminal, SynchronizationTerminal::Settled);
        assert!(result.changed);
        assert_eq!(result.visual_difference_remains, remains);
    }
}

#[tokio::test]
async fn leaving_the_foreground_settles_home_and_stays_a_failure_for_any_other_action() {
    for expected in [true, false] {
        let mut wait = SignalWait::new(semantic(SynchronizationMode::Settled, 1_000), SECOND);
        wait.semantic_baseline = Some(baseline());
        wait.expects_application_to_leave = expected;
        let result = SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || async {
            Err(TrailError::new(TrailErrorCode::ApplicationNotForeground, "left"))
        })
        .await;
        assert!(result.snapshot_after_settling().is_none());
        if expected {
            assert_eq!(result.terminal, SynchronizationTerminal::Settled);
            assert!(result.changed);
            assert_eq!(result.failure_code, None);
        } else {
            assert_eq!(result.terminal, SynchronizationTerminal::Failed);
            assert_eq!(result.failure_code, Some(TrailErrorCode::ApplicationNotForeground));
        }
    }
}

#[tokio::test]
async fn a_combined_settle_waits_until_both_channels_are_quiet() {
    let changed = snapshot("semantic-changed", "B");
    let visual_baseline = visual(0, 1);
    let visual_transition = visual(128, 3);
    let set =
        |visual: &VisualObservation| ObservationSet { semantic: Some(changed.clone()), visual: Some(visual.clone()) };
    let script = Script::new([set(&visual(255, 2)), set(&visual_transition)]);
    let mut wait = SignalWait::new(
        policy(SynchronizationMode::Settled, SynchronizationSignal::SemanticAndVisual, 1_000, 100, 200),
        SECOND,
    );
    wait.semantic_baseline = Some(baseline());
    wait.visual_baseline = Some(visual_baseline);
    let result = SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || {
        let next = script.next();
        async move { Ok(next) }
    })
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert_eq!(result.observation_count, 4);
    assert_eq!(result.timing.total_nanoseconds, 300 * MS);
    assert_eq!(result.terminal_snapshot.unwrap().semantic_fingerprint, changed.semantic_fingerprint);
    assert_eq!(result.terminal_visual_observation.unwrap().fingerprint(), visual_transition.fingerprint());
}

#[tokio::test]
async fn a_tap_that_flips_only_the_check_state_is_a_change() {
    let result = observe(
        semantic(SynchronizationMode::Change, 1_000),
        screen("baseline", "Wi-Fi", Some(false), false),
        1_000,
        vec![screen("toggled", "Wi-Fi", Some(true), false)],
    )
    .await;
    assert_eq!(result.terminal, SynchronizationTerminal::Changed);
    assert!(result.changed);
}

async fn settle_without_baseline(script: Vec<Snapshot>, first: Snapshot) -> SynchronizationResult {
    let script = Script::new(script);
    let mut wait = SignalWait::new(semantic(SynchronizationMode::Settled, 1_000), SECOND);
    wait.semantic_baseline = Some(first);
    wait.requires_change = false;
    SynchronizationEngine::observe_signals(wait, &AdvancingClock::default(), || {
        let next = script.next();
        async move { Ok(ObservationSet { semantic: Some(next), visual: None }) }
    })
    .await
}

#[tokio::test]
async fn settled_without_a_baseline_returns_once_the_screen_is_quiet() {
    let still = snapshot("baseline", "A");
    let result = settle_without_baseline(vec![still.clone()], still).await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert!(!result.changed);
    assert_eq!(result.timing.total_nanoseconds, 200 * MS);
    assert_eq!(result.timing.first_change_nanoseconds, None);
    assert_eq!(result.timing.settle_nanoseconds, Some(200 * MS));
}

#[tokio::test]
async fn settled_without_a_baseline_restarts_the_quiet_window_on_every_change() {
    let first = baseline();
    let done = snapshot("done", "C");
    let script = vec![first.clone(), snapshot("loading", "B"), done.clone(), done.clone(), done];
    let result = settle_without_baseline(script, first).await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert!(result.changed);
    assert_eq!(terminal_id(&result), "done");
    // Observed B at 100 ms and C at 200 ms; quiet from 200 ms for the 200 ms window.
    assert_eq!(result.timing.total_nanoseconds, 400 * MS);
    assert_eq!(result.timing.first_change_nanoseconds, Some(100 * MS));
}

#[tokio::test]
async fn settled_with_a_baseline_still_requires_a_change() {
    let result = observe(semantic(SynchronizationMode::Settled, 500), baseline(), 500, vec![baseline()]).await;
    assert_eq!(result.terminal, SynchronizationTerminal::TimedOut);
    assert!(!result.changed);
}

/// A step is a read that answers, or one that stalls until the instant and is then abandoned with
/// its Runner kept.
#[derive(Clone)]
enum Step {
    Value(Snapshot),
    Abandoned(u64),
}

async fn settle_abandoning(steps: Vec<Step>) -> SynchronizationResult {
    let clock = AdvancingClock::default();
    let script = Script::new(steps);
    SynchronizationEngine::observe(
        semantic(SynchronizationMode::Settled, 1_000),
        baseline(),
        None,
        SECOND,
        &clock,
        || {
            let outcome = match script.next() {
                Step::Value(snapshot) => Ok(snapshot),
                Step::Abandoned(until) => {
                    clock.advance(until);
                    Err(TrailError::new(TrailErrorCode::Timeout, "The Android Runner operation exceeded its deadline.")
                        .retryable(true)
                        .abandoned_runner_read())
                }
            };
            async move { outcome }
        },
    )
    .await
}

#[tokio::test]
async fn an_abandoned_read_is_not_a_failure_and_the_settle_reads_again() {
    let terminal = snapshot("terminal", "C");
    let value = || Step::Value(terminal.clone());
    let result = settle_abandoning(vec![value(), Step::Abandoned(150 * MS), value(), value(), value()]).await;
    assert_eq!(result.terminal, SynchronizationTerminal::Settled);
    assert_eq!(result.failure_code, None);
    assert_eq!(terminal_id(&result), "terminal");
    // Quiet restarted at the abandoned read (150 ms), so it settles 200 ms later.
    assert_eq!(result.timing.total_nanoseconds, 350 * MS);
}

#[tokio::test]
async fn a_read_abandoned_at_the_deadline_answers_timed_out_never_failed() {
    let result = settle_abandoning(vec![Step::Abandoned(SECOND)]).await;
    assert_eq!(result.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(result.failure_code, None);
}
