use std::collections::{BTreeSet, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_application::{
    ApplicationContextConnection, ApplicationContextHealth, ApplicationContextHeartbeat,
    ApplicationContextObservationStream, SessionApplicationContext,
};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, Capabilities, EventSender, RuntimeClock, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_runtime::{
    ApplicationContextFields, ApplicationContextObservation, ApplicationPresence, ApplicationPresenceExt,
    ApplicationRunState, ApplicationSelectionKey, ApplicationSurface, ApplicationTarget, DeviceSessionConnection,
    SessionTeardownReport,
};

#[derive(Default)]
struct Script {
    /// The reads in order; the last one repeats.
    pulls: Vec<ApplicationContextObservation>,
    pulls_read: usize,
    failing_pulls: usize,
    observer_requests: usize,
    /// The observations in order; with none left the platform does not open one.
    streams: VecDeque<ApplicationContextObservationStream>,
    heartbeat: Option<ApplicationContextHeartbeat>,
}

struct TestConnection {
    script: Mutex<Script>,
    events: EventSender<TrailResult<ApplicationContextObservation>>,
    terminations: Arc<AtomicUsize>,
}

impl TestConnection {
    fn new(initial: ApplicationContextObservation) -> Arc<Self> {
        let (events, stream) = event_stream(Buffering::Unbounded);
        let terminations = Arc::new(AtomicUsize::new(0));
        let counter = terminations.clone();
        events.on_termination(move |_| {
            counter.fetch_add(1, Ordering::SeqCst);
        });
        Arc::new(Self {
            script: Mutex::new(Script { pulls: vec![initial], streams: VecDeque::from([stream]), ..Script::default() }),
            events,
            terminations,
        })
    }

    fn pull_count(&self) -> usize {
        self.script.lock().unwrap().pulls_read
    }

    fn fail_next_pulls(&self, count: usize) {
        self.script.lock().unwrap().failing_pulls = count;
    }

    fn enqueue_pull(&self, value: ApplicationContextObservation) {
        self.script.lock().unwrap().pulls.push(value);
    }

    fn emit(&self, value: ApplicationContextObservation) {
        self.events.send(Ok(value));
    }

    fn observer_requests(&self) -> usize {
        self.script.lock().unwrap().observer_requests
    }

    /// One more observation after those already queued; the sender drives it.
    fn enqueue_stream(&self) -> EventSender<TrailResult<ApplicationContextObservation>> {
        let (events, stream) = event_stream(Buffering::Unbounded);
        self.script.lock().unwrap().streams.push_back(stream);
        events
    }
}

fn link_lost() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The device's service link failed.").retryable(true)
}

impl Capabilities for TestConnection {}

#[async_trait]
impl DeviceSessionConnection for TestConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.events.finish();
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl ApplicationContextConnection for TestConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        let mut script = self.script.lock().unwrap();
        script.observer_requests += 1;
        script.streams.pop_front().ok_or_else(link_lost)
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        let mut script = self.script.lock().unwrap();
        if script.failing_pulls > 0 {
            script.failing_pulls -= 1;
            return Err(TrailError::new(TrailErrorCode::Timeout, "The guest log read exceeded its deadline."));
        }
        let index = script.pulls_read.min(script.pulls.len() - 1);
        script.pulls_read += 1;
        Ok(script.pulls[index].clone())
    }

    fn application_context_heartbeat(&self) -> ApplicationContextHeartbeat {
        self.script.lock().unwrap().heartbeat.unwrap_or(ApplicationContextHeartbeat::EveryInterval)
    }
}

fn fields(surface: ApplicationSurface, generation: u64, sequence: u64) -> ApplicationContextFields {
    ApplicationContextFields {
        surface,
        visible_application_ids: None,
        evidence: None,
        run_state: None,
        home_application_id: None,
        generation,
        sequence,
        observed_at_monotonic_nanoseconds: sequence,
    }
}

fn observation(app: &str, generation: u64, sequence: u64) -> ApplicationContextObservation {
    let surface = ApplicationSurface::Application(app.to_owned());
    ApplicationContextObservation::new(fields(surface, generation, sequence)).unwrap()
}

fn running(surface: ApplicationSurface, sequence: u64, apps: &[&str]) -> ApplicationContextObservation {
    let apps: BTreeSet<String> = apps.iter().map(ToString::to_string).collect();
    let mut fields = fields(surface, 1, sequence);
    fields.run_state = Some(ApplicationRunState::new(apps, BTreeSet::new(), true));
    ApplicationContextObservation::new(fields).unwrap()
}

struct Fixture {
    clock: Arc<FakeRuntimeClock>,
    connection: Arc<TestConnection>,
    context: SessionApplicationContext,
}

fn fixture(initial: ApplicationContextObservation, heartbeat: u64, degraded: u64, ceiling: u64) -> Fixture {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = TestConnection::new(initial);
    let context =
        SessionApplicationContext::with_intervals(connection.clone(), clock.clone(), heartbeat, degraded, ceiling);
    Fixture { clock, connection, context }
}

/// Long intervals: only what a test drives happens.
fn quiet(initial: ApplicationContextObservation) -> Fixture {
    fixture(initial, 1_000_000_000_000, 1_000_000_000_000, 1_000_000_000_000)
}

async fn until(condition: impl Fn() -> bool) {
    for _ in 0..1_000 {
        if condition() {
            return;
        }
        tokio::task::yield_now().await;
    }
    assert!(condition(), "the condition never held");
}

async fn wait_for_observation(context: &SessionApplicationContext, app: &str, sequence: u64) {
    let surface = ApplicationSurface::Application(app.to_owned());
    until(|| {
        let snapshot = context.snapshot();
        snapshot.surface == surface && snapshot.sequence == Some(sequence)
    })
    .await;
}

async fn wait_for_ignored(context: &SessionApplicationContext, count: u64) {
    until(|| context.snapshot().metrics.ignored_observation_count >= count).await;
}

#[tokio::test]
async fn bootstrap_pulls_once_push_stays_hot_and_reads_do_not_pull() {
    let f = fixture(observation("app.first", 1, 1), 1_000, 100, 30_000);
    f.context.start().await.unwrap();
    assert_eq!(f.connection.pull_count(), 1);
    let initial = f.context.current_application().unwrap();
    assert_eq!(initial.0, "app.first");

    f.connection.emit(observation("app.first", 1, 2));
    wait_for_ignored(&f.context, 1).await;
    f.context.require_unchanged(&initial.0, initial.1).unwrap();

    f.connection.emit(observation("app.second", 1, 3));
    wait_for_observation(&f.context, "app.second", 3).await;
    let fenced = f.context.current_application().unwrap();
    assert_eq!(fenced.0, "app.second");
    f.connection.emit(observation("app.third", 1, 4));
    wait_for_observation(&f.context, "app.third", 4).await;
    let error = f.context.require_unchanged(&fenced.0, fenced.1).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationContextChanged);
    for _ in 0..5 {
        f.context.current_application().unwrap();
    }

    let snapshot = f.context.snapshot();
    assert_eq!(snapshot.health, ApplicationContextHealth::Healthy);
    assert_eq!(snapshot.metrics.pull_count, 1);
    assert_eq!(snapshot.metrics.event_count, 2);
    assert_eq!(snapshot.metrics.ignored_observation_count, 1);
    assert_eq!(f.connection.pull_count(), 1);
    f.context.stop().await;
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Stopped);
}

#[tokio::test]
async fn the_selected_app_dying_behind_an_unchanged_surface_is_applied() {
    let home = |sequence, apps: &[&str]| running(ApplicationSurface::Home, sequence, apps);
    let f = quiet(home(1, &["app.selected", "system.a"]));
    f.context.start().await.unwrap();
    f.context.select(&ApplicationTarget::identifier("app.selected").unwrap()).unwrap();
    let presence = |context: &SessionApplicationContext| context.snapshot().application_presence.map(|p| p.presence);
    assert_eq!(presence(&f.context), Some(ApplicationPresence::Background));

    // A system process coming and going changes nothing for the selection.
    f.connection.emit(home(2, &["app.selected", "system.b"]));
    wait_for_ignored(&f.context, 1).await;

    f.connection.emit(home(3, &["system.b"]));
    until(|| presence(&f.context) == Some(ApplicationPresence::NotRunning)).await;
    f.context.stop().await;
}

#[tokio::test]
async fn the_heartbeat_reconciles_and_reordered_observations_are_ignored() {
    let f = fixture(observation("app.first", 2, 5), 100, 20, 100);
    f.connection.enqueue_pull(observation("app.heartbeat", 2, 6));
    f.context.start().await.unwrap();
    f.connection.emit(observation("app.stale", 1, 99));
    wait_for_ignored(&f.context, 1).await;
    assert_eq!(f.context.current_application().unwrap().0, "app.first");
    assert_eq!(f.context.snapshot().metrics.ignored_observation_count, 1);

    f.clock.advance_to_sleep_until(100).await;
    wait_for_observation(&f.context, "app.heartbeat", 6).await;
    assert_eq!(f.context.snapshot().metrics.pull_count, 2);
    f.context.stop().await;
}

/// A context read rarely while quiet, started, with its reads after the first at `delays` apart
/// already done; and the time it is by then.
async fn quieted(delays: &[u64]) -> (Fixture, u64) {
    let f = fixture(observation("app.first", 1, 1), 100, 20, 100);
    f.connection.script.lock().unwrap().heartbeat = Some(ApplicationContextHeartbeat::RarerWhenQuiet);
    f.context.start().await.unwrap();
    let mut now = 0;
    for (read, delay) in (2..).zip(delays) {
        now += delay;
        f.clock.advance_to_sleep_until(now).await;
        until(|| f.connection.pull_count() == read).await;
    }
    (f, now)
}

#[tokio::test]
async fn a_quiet_context_is_read_less_and_less_often_and_a_change_brings_the_read_back() {
    let (f, now) = quieted(&[100, 200, 400, 800, 1_200, 1_200]).await;

    // One read follows a run of changes, an interval after the first of them.
    f.connection.emit(observation("app.second", 1, 2));
    wait_for_observation(&f.context, "app.second", 2).await;
    f.clock.wait_for_sleep_until(now + 100).await;
    f.clock.advance_by(60);
    f.connection.emit(observation("app.third", 1, 3));
    wait_for_observation(&f.context, "app.third", 3).await;
    f.clock.advance_to_sleep_until(now + 100).await;
    until(|| f.connection.pull_count() == 8).await;

    f.clock.wait_for_sleep_until(now + 300).await;
    f.context.stop().await;
}

#[tokio::test]
async fn a_lost_observation_is_recovered_within_an_interval_however_rare_the_reads_were() {
    let (f, now) = quieted(&[100, 200, 400]).await;
    f.connection.events.send(Err(link_lost()));
    until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;

    f.clock.advance_to_sleep_until(now + 100).await;
    until(|| f.context.snapshot().health == ApplicationContextHealth::Healthy).await;

    // Nothing observes until it is opened again: a read every interval.
    f.clock.advance_to_sleep_until(now + 200).await;
    until(|| f.connection.pull_count() == 6).await;
    f.context.stop().await;
}

#[tokio::test]
async fn a_relaunch_no_read_confirmed_is_read_within_an_interval_however_rare_the_reads_were() {
    let (f, now) = quieted(&[100, 200, 400]).await;

    assert!(!f.context.await_foreground_after_relaunch("app.first", 0).await.unwrap());
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::PullOnly);

    f.clock.advance_to_sleep_until(now + 100).await;
    until(|| f.context.snapshot().health == ApplicationContextHealth::Healthy).await;
    f.context.stop().await;
}

/// A context of a platform whose observation tells all a read does.
async fn observing(initial: ApplicationContextObservation) -> Fixture {
    let f = quiet(initial);
    f.connection.script.lock().unwrap().heartbeat = Some(ApplicationContextHeartbeat::RarerWhenQuiet);
    f.context.start().await.unwrap();
    f
}

/// `app.first` running in front, and its process gone. An observation is from the time of its number.
fn in_front(sequence: u64) -> ApplicationContextObservation {
    running(ApplicationSurface::Application("app.first".to_owned()), sequence, &["app.first"])
}

fn ended(sequence: u64) -> ApplicationContextObservation {
    running(ApplicationSurface::Home, sequence, &[])
}

const RELAUNCH_TIMEOUT: u64 = 10_000_000_000;

/// A relaunch asked for now, its process ended at once.
fn request_relaunch(f: &Fixture) {
    assert!(f.context.expect_relaunch("app.first"));
    f.context.relaunch_terminated();
}

fn await_relaunch(f: &Fixture) -> tokio::task::JoinHandle<TrailResult<bool>> {
    let context = f.context.clone();
    tokio::spawn(async move { context.await_foreground_after_relaunch("app.first", RELAUNCH_TIMEOUT).await })
}

#[tokio::test]
async fn a_relaunch_observed_ending_the_process_and_coming_back_is_confirmed_without_a_read() {
    // The observation may tell it before the launch even returned, or only after.
    for before_the_wait in [true, false] {
        let f = observing(in_front(1)).await;
        request_relaunch(&f);
        let notices = || {
            f.connection.emit(ended(2));
            f.connection.emit(in_front(3));
        };
        if before_the_wait {
            notices();
            wait_for_observation(&f.context, "app.first", 3).await;
        }
        let wait = await_relaunch(&f);
        if !before_the_wait {
            f.clock.wait_for_sleep_until(1_000_000_000).await;
            notices();
        }
        assert!(wait.await.unwrap().unwrap());
        assert_eq!(f.connection.pull_count(), 1, "before the wait: {before_the_wait}");
        f.context.stop().await;
    }
}

#[tokio::test]
async fn a_relaunch_the_observation_does_not_show_is_read_after_a_second() {
    let f = observing(in_front(1)).await;
    f.connection.enqueue_pull(in_front(4));
    request_relaunch(&f);
    // The process about to end went behind Home and came back: it is still the same one.
    f.connection.emit(running(ApplicationSurface::Home, 2, &["app.first"]));
    f.connection.emit(in_front(3));
    wait_for_observation(&f.context, "app.first", 3).await;

    let wait = await_relaunch(&f);
    f.clock.wait_for_sleep_until(1_000_000_000).await;
    assert_eq!(f.connection.pull_count(), 1);
    f.clock.advance_to_sleep_until(1_000_000_000).await;
    assert!(wait.await.unwrap().unwrap());
    assert_eq!(f.connection.pull_count(), 2);
    f.context.stop().await;
}

#[tokio::test]
async fn a_relaunch_is_not_confirmed_by_late_notices_of_the_one_before() {
    let f = observing(in_front(1)).await;
    f.clock.advance_to(100);
    request_relaunch(&f);
    // The previous end and opening, from before this request.
    f.connection.emit(ended(50));
    f.connection.emit(in_front(60));
    wait_for_observation(&f.context, "app.first", 60).await;
    let wait = await_relaunch(&f);
    f.clock.wait_for_sleep_until(1_000_000_100).await;

    f.connection.emit(ended(110));
    f.connection.emit(in_front(120));
    assert!(wait.await.unwrap().unwrap());
    assert_eq!(f.context.snapshot().sequence, Some(120));
    assert_eq!(f.connection.pull_count(), 1);
    f.context.stop().await;
}

#[tokio::test]
async fn a_relaunch_is_not_confirmed_by_an_app_that_crashed_and_came_back_before_it_was_ended() {
    let f = observing(in_front(1)).await;
    assert!(f.context.expect_relaunch("app.first"));
    f.clock.advance_to(30);
    f.context.relaunch_terminated();
    // All late: the crash, the app back by itself, and the end this relaunch asked for.
    f.connection.emit(ended(10));
    f.connection.emit(in_front(20));
    wait_for_observation(&f.context, "app.first", 20).await;
    let wait = await_relaunch(&f);
    f.clock.wait_for_sleep_until(1_000_000_030).await;

    f.connection.emit(ended(25));
    f.connection.emit(in_front(40));
    assert!(wait.await.unwrap().unwrap());
    assert_eq!(f.context.snapshot().sequence, Some(40));
    assert_eq!(f.connection.pull_count(), 1);
    f.context.stop().await;
}

#[tokio::test]
async fn a_relaunch_is_read_at_once_when_the_observation_would_not_tell_it() {
    enum Case {
        Lost,
        TellsLess,
        NotRunning,
        Behind,
    }
    for (name, case) in [
        ("lost", Case::Lost),
        ("tells less", Case::TellsLess),
        ("not running", Case::NotRunning),
        ("behind another app", Case::Behind),
    ] {
        let f = match case {
            Case::Lost => observing(in_front(1)).await,
            Case::NotRunning => observing(ended(1)).await,
            Case::Behind => {
                let other = ApplicationSurface::Application("app.second".to_owned());
                observing(running(other, 1, &["app.first", "app.second"])).await
            }
            Case::TellsLess => {
                let f = quiet(in_front(1));
                f.context.start().await.unwrap();
                f
            }
        };
        f.connection.enqueue_pull(in_front(3));
        assert_eq!(f.context.expect_relaunch("app.first"), matches!(case, Case::Lost), "{name}");
        match case {
            Case::Lost => {
                f.connection.events.send(Err(link_lost()));
                until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;
            }
            // The first opening, asked for right before, arrives now: the process to replace.
            Case::NotRunning => {
                f.connection.emit(in_front(2));
                wait_for_observation(&f.context, "app.first", 2).await;
            }
            Case::TellsLess | Case::Behind => {}
        }
        assert!(f.context.await_foreground_after_relaunch("app.first", RELAUNCH_TIMEOUT).await.unwrap());
        assert_eq!(f.connection.pull_count(), 2, "{name}");
        f.context.stop().await;
    }
}

#[tokio::test]
async fn element_input_grounds_on_the_package_drawing_a_system_surface() {
    let owner = "com.example.permissions";
    let surface = ApplicationSurface::SystemUi { owner: Some(owner.to_owned()) };
    let f = quiet(ApplicationContextObservation::new(fields(surface, 1, 3)).unwrap());
    f.context.start().await.unwrap();

    assert_eq!(f.context.input_application().unwrap(), (owner.to_owned(), 3, true));
    f.context.require_unchanged(owner, 3).unwrap();
    assert!(f.context.current_application().is_err());
    f.context.stop().await;
}

#[tokio::test]
async fn awaiting_an_app_in_front_pulls_until_it_is_observed() {
    let f = fixture(observation("app.home", 2, 5), 1_000_000, 1_000_000, 1_000_000);
    f.connection.enqueue_pull(observation("app.home", 2, 5));
    f.connection.enqueue_pull(observation("app.launched", 2, 6));
    f.context.start().await.unwrap();

    let context = f.context.clone();
    let wait = tokio::spawn(async move { context.await_foreground_polling("app.launched", 1_000, 100).await });
    for step in 1..=2 {
        f.clock.advance_to_sleep_until(step * 100).await;
    }
    assert!(wait.await.unwrap().unwrap());
    assert_eq!(f.context.current_application().unwrap().0, "app.launched");
    f.context.stop().await;
}

#[tokio::test]
async fn awaiting_an_app_that_stays_hidden_returns_false_at_the_deadline() {
    let f = fixture(observation("app.home", 2, 5), 1_000_000, 1_000_000, 1_000_000);
    f.context.start().await.unwrap();

    let context = f.context.clone();
    let wait = tokio::spawn(async move { context.await_foreground_polling("app.launched", 250, 100).await });
    for deadline in [100, 200, 250] {
        f.clock.advance_to_sleep_until(deadline).await;
    }
    assert!(!wait.await.unwrap().unwrap());
    f.context.stop().await;
}

#[tokio::test]
async fn a_first_read_that_fails_starts_degraded_and_recovers() {
    let f = fixture(observation("app.first", 1, 1), 1_000, 20, 30_000);
    f.connection.fail_next_pulls(1);

    f.context.start().await.unwrap();
    let degraded = f.context.snapshot();
    assert_eq!(degraded.surface, ApplicationSurface::Unknown);
    assert_eq!(degraded.health, ApplicationContextHealth::PullOnly);
    assert_eq!(degraded.last_failure_code, Some(TrailErrorCode::Timeout));

    f.clock.advance_to_sleep_until(20).await;
    wait_for_observation(&f.context, "app.first", 1).await;
    f.context.stop().await;
}

#[tokio::test]
async fn a_degraded_context_backs_off_to_its_ceiling_and_a_success_starts_over() {
    let f = fixture(observation("app.first", 1, 1), 1_000, 20, 100);
    // The bootstrap read and four more fail; the sixth succeeds.
    f.connection.fail_next_pulls(5);
    f.context.start().await.unwrap();

    let mut now = 0;
    for delay in [20, 40, 80, 100, 100] {
        now += delay;
        f.clock.advance_to_sleep_until(now).await;
    }
    wait_for_observation(&f.context, "app.first", 1).await;
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Healthy);
    assert_eq!(f.context.snapshot().metrics.pull_count, 6);

    // Healthy again: the heartbeat interval. A failure after it starts at the first delay.
    f.connection.fail_next_pulls(1);
    now += 1_000;
    f.clock.advance_to_sleep_until(now).await;
    f.clock.wait_for_sleep_until(now + 20).await;
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::PullOnly);
    f.context.stop().await;
}

#[tokio::test]
async fn an_observation_that_ends_is_opened_again_and_followed() {
    let f = fixture(observation("app.first", 1, 1), 1_000, 20, 100);
    let reopened = f.connection.enqueue_stream();
    f.context.start().await.unwrap();

    f.connection.events.send(Err(link_lost()));
    until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;
    assert_eq!(f.context.snapshot().last_failure_code, Some(TrailErrorCode::CapabilityUnavailable));
    assert_eq!(f.connection.observer_requests(), 1);

    f.clock.advance_by(20);
    until(|| f.connection.observer_requests() == 2).await;
    reopened.send(Ok(observation("app.second", 1, 2)));
    wait_for_observation(&f.context, "app.second", 2).await;
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Healthy);
    f.context.stop().await;
}

#[tokio::test]
async fn an_observation_that_does_not_open_again_is_retried_less_often_and_leaves_the_context_healthy() {
    let f = fixture(observation("app.first", 1, 1), 1_000_000, 20, 100);
    f.context.start().await.unwrap();
    f.connection.events.send(Err(link_lost()));
    until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;
    f.context.operation_snapshot(&ApplicationSelectionKey::Shared, None).await.unwrap();
    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Healthy);

    let requests = || f.connection.observer_requests();
    for (opened, delay) in (1..).zip([20, 40, 80, 100, 100]) {
        f.clock.advance_by(delay - 1);
        tokio::task::yield_now().await;
        assert_eq!(requests(), opened, "opened before {delay}");
        f.clock.advance_by(1);
        until(|| requests() == opened + 1).await;
        assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Healthy);
    }

    // One that stayed open and brought nothing may have missed a change: the context is read again,
    // and the next one is not tried sooner.
    let quiet = f.connection.enqueue_stream();
    let opened = requests();
    f.clock.advance_by(100);
    until(|| requests() == opened + 1).await;
    f.clock.advance_by(20);
    quiet.send(Err(link_lost()));
    until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;
    f.context.operation_snapshot(&ApplicationSelectionKey::Shared, None).await.unwrap();

    // One that works and ends starts over at the first delay.
    let working = f.connection.enqueue_stream();
    f.clock.advance_by(99);
    tokio::task::yield_now().await;
    assert_eq!(requests(), opened + 1);
    f.clock.advance_by(1);
    working.send(Ok(observation("app.second", 1, 2)));
    wait_for_observation(&f.context, "app.second", 2).await;
    working.finish();
    until(|| f.context.snapshot().health == ApplicationContextHealth::PullOnly).await;
    let opened = requests();
    f.clock.advance_by(20);
    until(|| requests() == opened + 1).await;
    f.context.stop().await;
}

#[tokio::test]
async fn stop_is_awaitable_idempotent_and_leaves_no_work() {
    let f = fixture(observation("app.first", 1, 1), 100, 20, 100);
    f.context.start().await.unwrap();
    until(|| f.connection.script.lock().unwrap().observer_requests > 0).await;
    f.clock.wait_for_pending_sleeps(1).await;

    let stops: Vec<_> = (0..8)
        .map(|_| {
            let context = f.context.clone();
            tokio::spawn(async move { context.stop().await })
        })
        .collect();
    for stop in stops {
        stop.await.unwrap();
    }

    assert_eq!(f.context.snapshot().health, ApplicationContextHealth::Stopped);
    assert_eq!(f.connection.terminations.load(Ordering::SeqCst), 1);
    assert_eq!(f.clock.pending_sleeps(), 0);

    f.context.stop().await;
    assert_eq!(f.connection.terminations.load(Ordering::SeqCst), 1);
    assert_eq!(f.clock.pending_sleeps(), 0);
}

#[tokio::test]
async fn snapshot_observation_bootstraps_immediately_and_publishes_updates() {
    let f = quiet(observation("app.first", 1, 1));
    f.context.start().await.unwrap();

    let mut stream = f.context.observe_snapshots();
    let bootstrap = stream.next().await.unwrap();
    assert_eq!(bootstrap.surface, ApplicationSurface::Application("app.first".to_owned()));
    assert_eq!(bootstrap.sequence, Some(1));
    assert_eq!(bootstrap.health, ApplicationContextHealth::Healthy);

    f.connection.emit(observation("app.second", 1, 2));
    let update = stream.next().await.unwrap();
    assert_eq!(update.sequence, Some(2));
    assert_eq!(update.metrics.event_count, 1);
    f.context.stop().await;
}

#[tokio::test]
async fn slow_snapshot_observers_retain_only_the_latest_unread_update() {
    let f = quiet(observation("app.first", 1, 1));
    f.context.start().await.unwrap();
    let mut stream = f.context.observe_snapshots();
    stream.next().await.unwrap();

    for (app, sequence) in [("app.second", 2), ("app.third", 3), ("app.latest", 4)] {
        f.connection.emit(observation(app, 1, sequence));
    }
    wait_for_observation(&f.context, "app.latest", 4).await;

    let latest = stream.next().await.unwrap();
    assert_eq!(latest.sequence, Some(4));
    assert_eq!(latest.metrics.event_count, 3);
    f.context.stop().await;
}

#[tokio::test]
async fn stopping_publishes_a_terminal_snapshot_and_closes_observers() {
    let f = quiet(observation("app.first", 1, 1));
    f.context.start().await.unwrap();
    let mut stream = f.context.observe_snapshots();
    stream.next().await.unwrap();

    f.context.stop().await;

    let terminal = stream.next().await.unwrap();
    assert_eq!(terminal.health, ApplicationContextHealth::Stopped);
    assert_eq!(stream.next().await, None);
    assert_eq!(f.context.snapshot_subscriber_count(), 0);
}

#[tokio::test]
async fn dropping_a_snapshot_stream_removes_its_subscriber_at_once() {
    let f = quiet(observation("app.first", 1, 1));
    f.context.start().await.unwrap();

    let stream = f.context.observe_snapshots();
    assert_eq!(f.context.snapshot_subscriber_count(), 1);
    drop(stream);

    assert_eq!(f.context.snapshot_subscriber_count(), 0);
    f.context.stop().await;
}

#[tokio::test]
async fn a_stale_cached_app_is_overturned_by_a_fresh_read() {
    let f = quiet(observation("app.other", 1, 1));
    f.context.start().await.unwrap();
    f.connection.enqueue_pull(observation("app.target", 1, 2));

    let context = f.context.clone();
    let confirmation = tokio::spawn(async move { context.confirm_foreground_within("app.target", 200_000_000).await });
    f.clock.advance_to_sleep_until(100_000_000).await;

    assert!(confirmation.await.unwrap());
    assert_eq!(f.context.current_application().unwrap().0, "app.target");
    f.context.stop().await;
}

#[tokio::test]
async fn another_app_in_front_for_the_whole_window_leaves_no_pending_launch() {
    let other = |sequence| {
        running(ApplicationSurface::Application("app.other".to_owned()), sequence, &["app.other", "app.target"])
    };
    let f = quiet(other(1));
    f.context.start().await.unwrap();
    f.context.select(&ApplicationTarget::identifier("app.target").unwrap()).unwrap();
    f.connection.enqueue_pull(other(2));

    let context = f.context.clone();
    let confirmation = tokio::spawn(async move { context.confirm_foreground_within("app.target", 200_000_000).await });
    f.clock.advance_to_sleep_until(100_000_000).await;
    f.clock.advance_to_sleep_until(200_000_000).await;
    assert!(!confirmation.await.unwrap());

    // A leftover pending launch would make this read wait on the manual clock for the grace
    // period; with none it pulls once and answers at once.
    let presence = f.context.presence_for_reading("app.target").await.unwrap();
    assert!(!presence.presence.draws_readable_screen());
    assert!(f.clock.now() == 200_000_000);
    f.context.stop().await;
}
