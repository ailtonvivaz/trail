//! Tolerant search, the element wait's evaluator and its loop.

use crate::support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use support::*;
use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::*;

const APP: &str = "app.fixture";
const MS: u64 = 1_000_000;
const SECOND: u64 = 1_000 * MS;
const OWNER: &str = "com.google.android.permissioncontroller";
const ALLOW_ID: &str = "com.android.permissioncontroller:id/permission_allow_button";

type Snapshot = Arc<PerceptionSnapshot>;

#[derive(Clone, Copy)]
struct Seed {
    identifier: Option<&'static str>,
    label: Option<&'static str>,
    enabled: bool,
    x: f64,
    y: f64,
}

fn labelled(label: &'static str) -> Seed {
    Seed { identifier: None, label: Some(label), enabled: true, x: 10.0, y: 20.0 }
}

impl Seed {
    fn at(mut self, x: f64, y: f64) -> Self {
        (self.x, self.y) = (x, y);
        self
    }
    fn id(mut self, identifier: &'static str) -> Self {
        self.identifier = Some(identifier);
        self
    }
}

/// A 100x200 pt screen with the given buttons under one root. `system_owner` makes the root a
/// system `window` over the app, the shape of an Android permission dialog.
fn screen(seeds: &[Seed], system_owner: Option<&str>, truncated: bool) -> Snapshot {
    let role = match system_owner {
        None => PerceptionRole::Application,
        Some(_) => PerceptionRole::Window,
    };
    let mut root = node(0, None, role, "Application", rect(0.0, 0.0, 100.0, 200.0));
    root.system_owner = system_owner.map(str::to_owned);
    let mut nodes = vec![root];
    for (offset, seed) in seeds.iter().enumerate() {
        let frame = rect(seed.x, seed.y, 30.0, 20.0);
        let mut built = node(offset + 1, Some(0), PerceptionRole::Button, "Button", frame);
        built.accessibility_identifier = seed.identifier.map(str::to_owned);
        built.label = seed.label.map(str::to_owned);
        built.enabled = seed.enabled;
        nodes.push(built);
    }
    let mut observation = PlatformPerceptionObservation::new(APP, geometry(100.0, 200.0, 2.0), nodes);
    observation.truncated = truncated;
    observation.truncation_reason = truncated.then(|| "node_limit".to_owned());
    Arc::new(build_observation(observation))
}

fn snapshot(seeds: &[Seed]) -> Snapshot {
    screen(seeds, None, false)
}

fn partial(seeds: &[Seed]) -> Snapshot {
    screen(seeds, None, true)
}

fn permission_dialog() -> Snapshot {
    screen(&[labelled("Allow").id(ALLOW_ID)], Some(OWNER), false)
}

fn query(fields: ElementQueryFields) -> ElementQuery {
    ElementQuery::new(fields).unwrap()
}

fn by_value(value: &str, index: Option<i64>) -> ElementQuery {
    query(ElementQueryFields { value: Some(value.into()), index, ..ElementQueryFields::default() })
}

fn by_id(identifier: &str, index: Option<i64>) -> ElementQuery {
    query(ElementQueryFields {
        accessibility_identifier: Some(identifier.into()),
        index,
        ..ElementQueryFields::default()
    })
}

fn buttons() -> ElementQuery {
    query(ElementQueryFields { role: Some(PerceptionRole::Button), ..ElementQueryFields::default() })
}

fn condition(query: ElementQuery, until: ElementWaitUntil) -> ElementWaitCondition {
    ElementWaitCondition::new(query, until, None).unwrap()
}

fn policy(timeout: u64) -> InputCompletionPolicy {
    InputCompletionPolicy::new(InputCompletionPolicyFields {
        timeout_milliseconds: Some(timeout),
        poll_interval_milliseconds: Some(100),
        ..InputCompletionPolicyFields::mode(SynchronizationMode::Element)
    })
    .unwrap()
}

fn read_of(condition: &ElementWaitCondition, snapshot: &Snapshot) -> ElementRead {
    ElementRead { sighting: ElementSighting::perception(&condition.query, snapshot), snapshot: Some(snapshot.clone()) }
}

async fn no_probe(_: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
    Ok(None)
}

/// A wait that reads the scripted snapshots in order, with no platform hit-test.
async fn wait_on(condition: &ElementWaitCondition, timeout: u64, script: Vec<Snapshot>) -> ElementWaitRun {
    let script = Script::new(script);
    SynchronizationEngine::observe_element(
        condition,
        &policy(timeout),
        timeout * MS,
        &AdvancingClock::default(),
        || {
            let read = read_of(condition, &script.next());
            async move { Ok(read) }
        },
        no_probe,
    )
    .await
}

async fn failing(timeout: u64, until: ElementWaitUntil, error: TrailError) -> ElementWaitRun {
    let condition = condition(by_value("Done", None), until);
    SynchronizationEngine::observe_element(
        &condition,
        &policy(timeout),
        timeout * MS,
        &AdvancingClock::default(),
        || {
            let error = error.clone();
            async move { Err::<ElementRead, _>(error) }
        },
        no_probe,
    )
    .await
}

fn state(run: &ElementWaitRun) -> Option<ElementWaitState> {
    run.outcome.as_ref().map(|o| o.state)
}

#[test]
fn tolerant_text_is_trimmed_composed_and_case_insensitive() {
    assert!(exact_match(Some("Café"), "Cafe\u{301}"));
    assert!(!exact_match(Some("Continue"), "continue"));
    assert!(tolerant_match(Some("  Continue \n"), "continue"));
    assert!(tolerant_match(Some("CAFÉ"), "cafe\u{301}"));
    assert!(!tolerant_match(Some("Continue"), "   "));
    assert!(!tolerant_match(None, "x"));
    assert_eq!(match_fields(&[Some("Go"), Some("go")], "go"), Some(ElementMatchKind::Exact));
    assert_eq!(match_fields(&[Some(" GO ")], "go"), Some(ElementMatchKind::Tolerant));
    assert_eq!(match_fields(&[Some("Stop")], "go"), None);
}

#[test]
fn an_exact_match_wins_and_is_reported_exact() {
    let s = snapshot(&[labelled("Continue"), labelled("continue ").at(10.0, 60.0)]);
    let resolved = ElementQueryResolver::resolve(&by_value("Continue", None), &s).unwrap();
    assert_eq!(resolved.element.label.as_deref(), Some("Continue"));
    assert_eq!(resolved.matched_by, ElementMatchKind::Exact);
}

#[test]
fn a_unique_tolerant_match_is_accepted_and_reported_tolerant() {
    let s = snapshot(&[labelled("  Fazer Log-in "), labelled("Cancelar").at(10.0, 60.0)]);
    let resolved = ElementQueryResolver::resolve(&by_value("fazer log-in", None), &s).unwrap();
    assert_eq!(resolved.element.label.as_deref(), Some("  Fazer Log-in "));
    assert_eq!(resolved.matched_by, ElementMatchKind::Tolerant);
}

#[test]
fn several_tolerant_matches_stay_ambiguous() {
    let s = snapshot(&[labelled("OK "), labelled("ok").at(10.0, 60.0)]);
    let error = ElementQueryResolver::resolve(&by_value("Ok", None), &s).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetAmbiguous);
    assert_eq!(error.detail_value("matchedBy"), Some("tolerant"));
    // An index cannot pick among loose matches.
    assert!(ElementQueryResolver::resolve(&by_value("Ok", Some(1)), &s).is_err());
}

#[test]
fn an_explicit_accessibility_identifier_is_never_matched_loosely() {
    let s = snapshot(&[labelled("Send").id("Submit")]);
    let error = ElementQueryResolver::resolve(&by_id("submit", None), &s).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
}

#[test]
fn regrounding_retries_only_a_unique_tolerant_match_with_the_exact_target() {
    let s = snapshot(&[labelled("Allow Once")]);
    let request = |application: ApplicationTarget, value: &str| {
        InputActionRequest::new(
            "0f8b6a4e-1c2d-4e5f-8a9b-0c1d2e3f4a5b",
            InputAction::Element(Box::new(ElementInputAction::Tap { application, query: by_value(value, None) })),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            false,
        )
        .unwrap()
    };
    let retry = |request: &InputActionRequest| TolerantElementRegrounding::retry_request(request, APP, &s).unwrap();
    let loose = request(ApplicationTarget::identifier(APP).unwrap(), "allow once");
    let PlatformInputAction::Element(PlatformElementInputAction::Tap { application_id, target }) =
        retry(&loose).unwrap().action
    else {
        panic!("expected a tap");
    };
    assert_eq!(application_id, APP);
    assert_eq!(target.label.as_deref(), Some("Allow Once"));
    assert!(retry(&request(ApplicationTarget::Foreground, "Allow Once")).is_none());
    assert!(retry(&request(ApplicationTarget::Foreground, "Deny")).is_none());
}

#[test]
fn conditions_validate_their_text() {
    let make =
        |until, text: Option<&str>| ElementWaitCondition::new(by_value("Total", None), until, text.map(str::to_owned));
    assert!(make(ElementWaitUntil::HasText, None).is_err());
    assert!(make(ElementWaitUntil::Appears, Some("x")).is_err());
    assert!(make(ElementWaitUntil::HasText, Some("R$ 10")).is_ok());
}

#[test]
fn element_waits_require_a_condition_and_input_cannot_use_element_mode() {
    let element = policy(1_000);
    let go = condition(by_value("Go", None), ElementWaitUntil::Appears);
    let request = |application: Option<&str>, policy: InputCompletionPolicy, element| {
        SynchronizationWaitRequest::new(application.map(str::to_owned), policy, None, None, element)
    };
    assert!(request(Some(APP), element.clone(), Some(go.clone())).is_ok());
    assert!(request(Some(APP), element.clone(), None).is_err());
    let implicit = request(None, element, Some(go.clone())).unwrap();
    assert_eq!(implicit.application_id, None);
    assert_eq!(implicit.element, Some(go.clone()));
    let in_app = |mode| {
        InputCompletionPolicy::new(InputCompletionPolicyFields {
            application_id: Some(APP.to_owned()),
            ..InputCompletionPolicyFields::mode(mode)
        })
        .unwrap()
    };
    assert!(request(Some(APP), in_app(SynchronizationMode::Settled), Some(go)).is_err());
    let input = InputActionRequest::new(
        "0f8b6a4e-1c2d-4e5f-8a9b-0c1d2e3f4a5b",
        InputAction::Element(Box::new(ElementInputAction::Tap {
            application: ApplicationTarget::Foreground,
            query: by_value("Go", None),
        })),
        in_app(SynchronizationMode::Element),
        false,
        None,
        false,
    );
    assert!(input.is_err());
}

fn found(element: ElementWaitElement, on_screen: usize) -> ElementSighting {
    ElementSighting::new(
        ElementSightingSelection::Found { element: Box::new(element), candidate_count: 1 },
        Some(ElementMatchKind::Exact),
        on_screen,
    )
}

fn total(frame: ScreenRect, enabled: bool, on_screen: bool) -> ElementWaitElement {
    ElementWaitElement {
        label: Some("Total: 3".to_owned()),
        role: Some(PerceptionRole::Button),
        frame_in_screen_points: Some(frame),
        enabled: Some(enabled),
        on_screen,
        activation_point: on_screen.then(|| NormalizedPoint::new(0.5, 0.5).unwrap()),
        ..ElementWaitElement::default()
    }
}

#[test]
fn the_evaluator_reports_each_condition_and_state() {
    use ElementWaitState as State;
    use ElementWaitUntil as Until;
    let make = |until, text: Option<&str>| {
        ElementWaitCondition::new(by_value("x", None), until, text.map(str::to_owned)).unwrap()
    };
    let judge = |sighting: &ElementSighting, until| ElementWaitEvaluator::evaluate(sighting, &make(until, None), None);
    let here = rect(10.0, 10.0, 40.0, 20.0);
    let present = found(total(here, true, true), 1);
    assert!(judge(&present, Until::Appears).satisfied);
    let disappearing = judge(&present, Until::Disappears);
    assert!(!disappearing.satisfied);
    assert_eq!(disappearing.state, State::Present);

    let gone = ElementSighting::new(ElementSightingSelection::NotFound, None, 0);
    assert!(judge(&gone, Until::Disappears).satisfied);
    assert_eq!(judge(&gone, Until::Appears).state, State::NotFound);

    let offscreen = found(total(rect(0.0, 900.0, 40.0, 20.0), true, false), 0);
    assert_eq!(judge(&offscreen, Until::Appears).state, State::Offscreen);
    assert!(judge(&offscreen, Until::Disappears).satisfied);

    // A sliver on screen with its center off it: present, but not actionable.
    let mut sliver = total(rect(10.0, -30.0, 40.0, 40.0), true, true);
    sliver.activation_point = None;
    let sliver = found(sliver, 1);
    assert_eq!(judge(&sliver, Until::Actionable).state, State::Offscreen);
    assert!(judge(&sliver, Until::Appears).satisfied);

    assert_eq!(judge(&present, Until::Actionable).state, State::Moving);
    let previous = rect(11.0, 10.0, 40.0, 20.0);
    let stable = ElementWaitEvaluator::evaluate(&present, &make(Until::Actionable, None), Some(&previous));
    assert_eq!(stable.state, State::Actionable);
    assert!(stable.needs_coverage);
    let cover = ElementCoverage::Covered { cause: "Tab Bar".to_owned() };
    let (covered, cause) = ElementWaitEvaluator::applying(Some(&cover), stable);
    assert_eq!(covered.state, State::Covered);
    assert!(!covered.satisfied);
    assert_eq!(cause.as_deref(), Some("Tab Bar"));

    let disabled = found(total(here, false, true), 1);
    assert_eq!(judge(&disabled, Until::Actionable).state, State::Disabled);

    let text = |wanted| ElementWaitEvaluator::evaluate(&present, &make(Until::HasText, Some(wanted)), None);
    let matched = text(" total: 3 ");
    assert!(matched.satisfied);
    assert_eq!(matched.text_matched_by, Some(ElementMatchKind::Tolerant));
    assert_eq!(text("Total: 4").state, State::TextMismatch);
}

#[tokio::test]
async fn the_loop_waits_until_the_element_appears() {
    let done = condition(by_value("Done", None), ElementWaitUntil::Appears);
    let absent = snapshot(&[labelled("Loading")]);
    let present = snapshot(&[labelled("Done")]);
    let run = wait_on(&done, 1_000, vec![absent.clone(), absent, present]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(run.observation_count, 3);
    assert!(run.state_changed);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
    let last = run.last_snapshot.unwrap();
    assert!(last.elements.iter().any(|e| e.label.as_deref() == Some("Done")));
}

#[tokio::test]
async fn a_timeout_reports_the_last_state_seen() {
    let pay = condition(by_value("Pay", None), ElementWaitUntil::Actionable);
    let mut disabled = labelled("Pay");
    disabled.enabled = false;
    let run = wait_on(&pay, 300, vec![snapshot(&[disabled])]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(state(&run), Some(ElementWaitState::Disabled));
    assert!(!run.outcome.unwrap().satisfied);
}

#[tokio::test]
async fn ambiguity_fails_at_once_like_the_tap() {
    let any = condition(buttons(), ElementWaitUntil::Appears);
    let two = snapshot(&[labelled("A"), labelled("B").at(10.0, 120.0)]);
    let run = wait_on(&any, 1_000, vec![two]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Failed);
    assert_eq!(run.failure_code, Some(TrailErrorCode::TargetAmbiguous));
    assert_eq!(run.observation_count, 1);
    assert_eq!(state(&run), Some(ElementWaitState::Ambiguous));
    assert_eq!(run.outcome.unwrap().candidate_count, 2);
}

#[tokio::test]
async fn actionable_needs_two_steady_reads_and_a_clear_hit_test() {
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let sliding = snapshot(&[labelled("Next").at(60.0, 20.0)]);
    let settled = snapshot(&[labelled("Next")]);
    let covers = [
        ElementCoverage::Covered { cause: "Toast".to_owned() },
        ElementCoverage::Unconfirmed,
        ElementCoverage::UnderScreen,
    ];
    for initial in covers {
        let script = Script::new([sliding.clone(), settled.clone()]);
        let probes = AtomicUsize::new(0);
        let run = SynchronizationEngine::observe_element(
            &next,
            &policy(1_000),
            SECOND,
            &AdvancingClock::default(),
            || {
                let read = read_of(&next, &script.next());
                async move { Ok(read) }
            },
            |_| {
                // Only the second probe confirms the recipient.
                let first = probes.fetch_add(1, Ordering::SeqCst) == 0;
                let coverage = if first { initial.clone() } else { ElementCoverage::Clear };
                async move { Ok(Some(coverage)) }
            },
        )
        .await;
        assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
        assert_eq!(state(&run), Some(ElementWaitState::Actionable));
        // sliding: present (no previous read); settled: moving (it moved since); settled: steady
        // but unconfirmed; settled: actionable.
        assert_eq!(run.observation_count, 4);
        assert_eq!(probes.load(Ordering::SeqCst), 2);
    }
}

#[tokio::test]
async fn an_element_under_a_screen_that_never_leaves_times_out_saying_so() {
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let settled = snapshot(&[labelled("Next")]);
    let run = SynchronizationEngine::observe_element(
        &next,
        &policy(1_000),
        SECOND,
        &AdvancingClock::default(),
        || {
            let read = read_of(&next, &settled);
            async move { Ok(read) }
        },
        |_| async { Ok(Some(ElementCoverage::UnderScreen)) },
    )
    .await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(run.total_nanoseconds, SECOND);
    let outcome = run.outcome.unwrap();
    assert_eq!((outcome.state, outcome.covered_by.as_deref()), (ElementWaitState::Covered, Some("another screen")));
}

#[tokio::test]
async fn a_coverage_probe_the_platform_holds_is_dropped_and_probed_again_at_the_next_poll() {
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let settled = snapshot(&[labelled("Next")]);
    let probes = AtomicUsize::new(0);
    let clock = AdvancingClock::default();
    let run = SynchronizationEngine::observe_element(
        &next,
        &policy(10_000),
        10 * SECOND,
        &clock,
        || {
            let read = read_of(&next, &settled);
            async move { Ok(read) }
        },
        |_| {
            // The first hit-test never answers; the second one does.
            let held = probes.fetch_add(1, Ordering::SeqCst) == 0;
            async move {
                if held {
                    std::future::pending::<()>().await;
                }
                Ok(Some(ElementCoverage::Clear))
            }
        },
    )
    .await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Actionable));
    // present; steady, its probe held until the budget; steady again and clear.
    assert_eq!(run.observation_count, 3);
    assert_eq!(probes.load(Ordering::SeqCst), 2);
    // Two polls and one probe budget, not the wait's ten seconds.
    assert_eq!(run.total_nanoseconds, 200 * MS + SynchronizationEngine::COVERAGE_PROBE_NANOSECONDS);
}

/// An actionable wait on `Next` whose every read takes `read_time`.
async fn slow_reads(read_time: u64) -> ElementWaitRun {
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let s = snapshot(&[labelled("Next")]);
    let clock = AdvancingClock::default();
    SynchronizationEngine::observe_element(
        &next,
        &policy(1_000),
        SECOND,
        &clock,
        || {
            clock.advance(clock.now() + read_time);
            let read = read_of(&next, &s);
            async move { Ok(read) }
        },
        |_| async { Ok(Some(ElementCoverage::Clear)) },
    )
    .await
}

#[tokio::test]
async fn a_coverage_probe_after_a_read_that_came_back_late_is_waited_for() {
    // The first read is instant; the second runs from 100 to 1300 ms, past the 1 s deadline. Its
    // hit-test still counts (which limit it gets is `coverage_probe_deadline`'s, tested beside it).
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let s = snapshot(&[labelled("Next")]);
    let clock = AdvancingClock::default();
    let reads = AtomicUsize::new(0);
    let run = SynchronizationEngine::observe_element(
        &next,
        &policy(1_000),
        SECOND,
        &clock,
        || {
            let late = reads.fetch_add(1, Ordering::SeqCst) == 1;
            clock.advance(clock.now() + if late { 1_200 * MS } else { 0 });
            let read = read_of(&next, &s);
            async move { Ok(read) }
        },
        |_| async { Ok(Some(ElementCoverage::Clear)) },
    )
    .await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Actionable));
    assert_eq!(run.observation_count, 2);
}

#[tokio::test]
async fn a_read_that_started_in_time_and_came_back_late_still_counts() {
    // 0 to 600 ms, then 700 to 1300 ms.
    let run = slow_reads(600 * MS).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Actionable));
    assert_eq!(run.observation_count, 2);
}

#[tokio::test]
async fn an_element_read_once_before_the_deadline_is_present_not_moving() {
    let run = slow_reads(950 * MS).await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
    assert_eq!(run.observation_count, 1);
}

#[tokio::test]
async fn a_gap_in_the_reads_breaks_the_proof_of_a_steady_frame() {
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let s = snapshot(&[labelled("Next")]);
    for error in [
        TrailError::new(TrailErrorCode::ObservationStale, "Screen changed during the read."),
        TrailError::new(TrailErrorCode::RunnerUnavailable, "Read interrupted.").retryable(true),
    ] {
        let clock = AdvancingClock::default();
        let run = SynchronizationEngine::observe_element(
            &next,
            &policy(300),
            300 * MS,
            &clock,
            || {
                let outcome = if clock.now() == 100 * MS { Err(error.clone()) } else { Ok(read_of(&next, &s)) };
                async move { outcome }
            },
            |_| async { Ok(Some(ElementCoverage::Clear)) },
        )
        .await;
        assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
        assert_eq!(state(&run), Some(ElementWaitState::Present));
        assert_eq!(run.last_read_error, None);
    }
}

/// An `appears` wait whose first `failures` reads fail with `error`.
async fn recovering(label: &'static str, failures: usize, error: TrailError) -> (ElementWaitRun, usize) {
    let wanted = condition(by_value(label, None), ElementWaitUntil::Appears);
    let s = snapshot(&[labelled(label)]);
    let reads = AtomicUsize::new(0);
    let run = SynchronizationEngine::observe_element(
        &wanted,
        &policy(1_000),
        SECOND,
        &AdvancingClock::default(),
        || {
            let outcome = if reads.fetch_add(1, Ordering::SeqCst) < failures {
                Err(error.clone())
            } else {
                Ok(read_of(&wanted, &s))
            };
            async move { outcome }
        },
        no_probe,
    )
    .await;
    (run, reads.load(Ordering::SeqCst))
}

fn stale_root() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The iOS Simulator's accessibility tree stays stale, so the screen cannot be read.",
    )
    .retryable(true)
}

#[tokio::test]
async fn a_read_made_stale_by_a_concurrent_mutation_is_read_again() {
    let stale =
        TrailError::new(TrailErrorCode::ObservationStale, "stale").detail("reason", "mutation_started_during_capture");
    let (run, reads) = recovering("Next", 1, stale).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(run.observation_count, 1);
    assert_eq!(reads, 2);
}

#[tokio::test]
async fn a_retryable_read_failure_does_not_end_the_wait() {
    let (run, _) = recovering("Done", 3, stale_root()).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
    assert_eq!(run.last_read_error, None);
}

#[tokio::test]
async fn a_failed_read_ends_the_wait_as_failed_with_its_code() {
    let gone = TrailError::new(TrailErrorCode::ApplicationNotForeground, "gone");
    let run = failing(1_000, ElementWaitUntil::Appears, gone).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Failed);
    assert_eq!(run.failure_code, Some(TrailErrorCode::ApplicationNotForeground));
    assert!(run.outcome.is_none());
}

#[tokio::test]
async fn only_retryable_failures_until_the_deadline_end_as_timed_out() {
    let run = failing(1_000, ElementWaitUntil::Appears, stale_root()).await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(run.last_read_error, Some(TrailErrorCode::CapabilityUnavailable));
    assert_eq!(run.failure_code, None);
    assert!(run.outcome.is_none());
}

#[tokio::test]
async fn a_session_ending_retryable_error_still_fails_fast() {
    let changed = TrailError::new(TrailErrorCode::DeviceChanged, "restarted").retryable(true);
    let run = failing(1_000, ElementWaitUntil::Disappears, changed).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Failed);
    assert_eq!(run.failure_code, Some(TrailErrorCode::DeviceChanged));
}

async fn observe_done(until: ElementWaitUntil, script: Vec<Snapshot>) -> ElementWaitRun {
    let done = condition(by_value("Done", None), until);
    wait_on(&done, 300, script).await
}

#[tokio::test]
async fn system_sheet_evidence_survives_projection_without_delaying_disappearance() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let root = node(0, None, PerceptionRole::Application, "AXApplication", rect(0.0, 0.0, 100.0, 200.0));
    let mut observation = PlatformPerceptionObservation::new(APP, geometry(100.0, 200.0, 2.0), vec![root]);
    observation.external_control = true;
    let canonical = Arc::new(build_observation(observation));
    let agent = AgentPerceptionProjector::default().project(&canonical);
    assert!(agent.external_control);
    assert_eq!((agent.quality, agent.truncated, agent.truncation_reason), (PerceptionQuality::Complete, false, None));
    let run = observe_done(ElementWaitUntil::Disappears, vec![canonical]).await;
    assert_eq!((run.terminal, run.observation_count), (SynchronizationTerminal::Satisfied, 1));
    assert_eq!(state(&run), Some(ElementWaitState::NotFound));
}

#[tokio::test]
async fn a_truncated_tree_cannot_establish_absence() {
    for until in [ElementWaitUntil::Disappears, ElementWaitUntil::Appears, ElementWaitUntil::Actionable] {
        let cut = partial(&[labelled("Other")]);
        let run = observe_done(until, vec![cut.clone()]).await;
        assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
        assert_eq!(run.last_read_error, Some(TrailErrorCode::CapabilityUnavailable));
        assert!(run.outcome.is_none());
        assert_eq!(run.last_snapshot, Some(cut));
    }
}

#[tokio::test]
async fn a_partial_tree_with_only_an_offscreen_match_waits_for_a_complete_read() {
    let cut = partial(&[labelled("Done").at(10.0, 900.0)]);
    let complete = snapshot(&[labelled("Done")]);
    let run = observe_done(ElementWaitUntil::Disappears, vec![cut, complete]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(run.last_read_error, None);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
}

#[tokio::test]
async fn a_complete_read_can_confirm_disappearance_after_a_partial_one() {
    let cut = partial(&[labelled("Other")]);
    let complete = snapshot(&[labelled("Other")]);
    let run = observe_done(ElementWaitUntil::Disappears, vec![cut, complete.clone()]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::NotFound));
    assert_eq!(run.last_snapshot, Some(complete));
}

#[tokio::test]
async fn an_on_screen_match_establishes_presence_in_a_truncated_tree() {
    let run = observe_done(ElementWaitUntil::Appears, vec![partial(&[labelled("Done")])]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
}

#[tokio::test]
async fn a_failed_final_read_keeps_the_last_completed_sighting() {
    let complete = snapshot(&[labelled("Other")]);
    let cut = partial(&[labelled("Other")]);
    let run = observe_done(ElementWaitUntil::Appears, vec![complete, cut]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(state(&run), Some(ElementWaitState::NotFound));
    assert_eq!(run.observation_count, 1);
    assert_eq!(run.last_read_error, Some(TrailErrorCode::CapabilityUnavailable));
}

#[test]
fn the_perception_sighting_counts_on_screen_candidates() {
    let s = snapshot(&[labelled("Row"), labelled("Row").at(10.0, 900.0)]);
    let sighting = ElementSighting::perception(&by_value("Row", None), &s);
    assert_eq!(sighting.candidate_count(), 2);
    assert_eq!(sighting.on_screen_candidate_count, 1);
    // Same narrowing as the tap: of two rows, the one on screen is the target.
    let element = sighting.element().unwrap();
    assert!(element.on_screen);
    assert_eq!(element.frame_in_screen_points.unwrap().y, 20.0);
    let indexed = ElementSighting::perception(&by_value("Row", Some(1)), &s);
    assert!(!indexed.element().unwrap().on_screen);
    assert!(indexed.element().unwrap().activation_point.is_none());
}

#[tokio::test]
async fn the_taps_tree_rule_covers_the_element() {
    let s = snapshot(&[labelled("Next"), labelled("Overlay").at(5.0, 15.0)]);
    let next = condition(by_value("Next", None), ElementWaitUntil::Actionable);
    let sighting = ElementSighting::perception(&next.query, &s);
    assert_eq!(sighting.tree_covered_by.as_deref(), Some("Overlay"));
    assert!(sighting.grounding.is_some());
    let probes = Mutex::new(0);
    let run = SynchronizationEngine::observe_element(
        &next,
        &policy(300),
        300 * MS,
        &AdvancingClock::default(),
        || {
            let read = read_of(&next, &s);
            async move { Ok(read) }
        },
        |_| {
            *probes.lock().unwrap() += 1;
            async { Ok(Some(ElementCoverage::Clear)) }
        },
    )
    .await;
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(state(&run), Some(ElementWaitState::Covered));
    assert_eq!(run.outcome.unwrap().covered_by.as_deref(), Some("Overlay"));
    // The tree already answered; the platform hit-test is not asked.
    assert_eq!(*probes.lock().unwrap(), 0);
}

#[tokio::test]
async fn a_miss_behind_a_system_dialog_is_a_system_overlay_with_its_owner() {
    let dialog = permission_dialog();
    let home = by_id("home.title", None);
    let sighting = |q: &ElementQuery, s: &Snapshot| ElementSighting::perception(q, s);
    assert_eq!(sighting(&home, &dialog).system_overlay_owner.as_deref(), Some(OWNER));
    // The dialog's own element is an ordinary hit.
    let allow = sighting(&by_id(ALLOW_ID, None), &dialog);
    assert_eq!(allow.system_overlay_owner, None);
    assert!(allow.element().is_some());
    // An index past the matches is a plain miss, as for the tap.
    let past = sighting(&by_id(ALLOW_ID, Some(3)), &dialog);
    assert_eq!(past.system_overlay_owner, None);
    // No system surface: the same miss is notFound.
    let plain = snapshot(&[labelled("Other")]);
    assert_eq!(sighting(&home, &plain).system_overlay_owner, None);

    let appears = condition(home, ElementWaitUntil::Appears);
    let run = wait_on(&appears, 300, vec![dialog]).await;
    // Keeps waiting until the deadline (the user may answer the dialog), then reports it.
    assert_eq!(run.terminal, SynchronizationTerminal::TimedOut);
    assert!(run.observation_count > 1);
    assert_eq!(state(&run), Some(ElementWaitState::SystemOverlay));
    let outcome = run.outcome.unwrap();
    assert_eq!(outcome.system_owner.as_deref(), Some(OWNER));
    assert!(!outcome.satisfied);
}

#[tokio::test]
async fn the_element_appearing_once_the_dialog_is_answered_satisfies_the_wait() {
    let covered = permission_dialog();
    let clear = snapshot(&[labelled("Home").id("home.title")]);
    let appears = condition(by_id("home.title", None), ElementWaitUntil::Appears);
    let run = wait_on(&appears, 1_000, vec![covered.clone(), covered, clear]).await;
    assert_eq!(run.terminal, SynchronizationTerminal::Satisfied);
    assert_eq!(state(&run), Some(ElementWaitState::Present));
    assert!(run.state_changed);
    assert_eq!(run.outcome.unwrap().system_owner, None);
}

#[test]
fn disappears_keeps_its_absence_rule_under_a_system_surface() {
    let disappears = condition(by_id("home.title", None), ElementWaitUntil::Disappears);
    let sighting = ElementSighting::perception(&disappears.query, &permission_dialog());
    let verdict = ElementWaitEvaluator::evaluate(&sighting, &disappears, None);
    assert_eq!(verdict.state, ElementWaitState::NotFound);
}
