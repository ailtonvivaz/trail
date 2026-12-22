//! A screen read of an app that draws no screen (background, not running) is refused with its
//! presence; an obscured or unknown app reads as before.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use trail_application::{ApplicationContextConnection, ApplicationContextObservationStream, SessionApplicationContext};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, Capabilities, EventSender, TrailErrorCode, TrailErrorDetail, TrailResult, event_stream};
use trail_runtime::{
    ApplicationContextEvidence, ApplicationContextFields, ApplicationContextObservation, ApplicationContextRevision,
    ApplicationPresence, ApplicationPresenceExt, ApplicationPresenceOrigin, ApplicationPresenceSnapshot,
    ApplicationRunState, ApplicationSurface, ApplicationTarget, DeviceSessionConnection, SessionTeardownReport,
};

use super::output::unreadable_application_error;

const APP: &str = "com.example.app";

/// Answers pulls in order and repeats the last one; never pushes.
struct ReadabilityContextConnection {
    pulls: Vec<ApplicationContextObservation>,
    pulls_read: Mutex<usize>,
    events: EventSender<TrailResult<ApplicationContextObservation>>,
    stream: Mutex<Option<ApplicationContextObservationStream>>,
}

impl ReadabilityContextConnection {
    fn new(pulls: Vec<ApplicationContextObservation>) -> Arc<Self> {
        assert!(!pulls.is_empty());
        let (events, stream) = event_stream(Buffering::Unbounded);
        Arc::new(Self { pulls, pulls_read: Mutex::new(0), events, stream: Mutex::new(Some(stream)) })
    }

    fn pull_count(&self) -> usize {
        *self.pulls_read.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Capabilities for ReadabilityContextConnection {}

#[async_trait]
impl DeviceSessionConnection for ReadabilityContextConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.events.finish();
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl ApplicationContextConnection for ReadabilityContextConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        Ok(self.stream.lock().unwrap_or_else(PoisonError::into_inner).take().expect("observed once"))
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        let mut pulls_read = self.pulls_read.lock().unwrap_or_else(PoisonError::into_inner);
        let value = self.pulls[(*pulls_read).min(self.pulls.len() - 1)].clone();
        *pulls_read += 1;
        Ok(value)
    }
}

fn fields(surface: ApplicationSurface, sequence: u64) -> ApplicationContextFields {
    ApplicationContextFields {
        surface,
        visible_application_ids: None,
        evidence: None,
        run_state: None,
        home_application_id: None,
        generation: 1,
        sequence,
        observed_at_monotonic_nanoseconds: 0,
    }
}

fn showing(surface: ApplicationSurface, sequence: u64) -> ApplicationContextObservation {
    ApplicationContextObservation::new(fields(surface, sequence)).unwrap()
}

fn home(running: &[&str], complete: bool, sequence: u64) -> ApplicationContextObservation {
    let mut fields = fields(ApplicationSurface::Home, sequence);
    let running: BTreeSet<String> = running.iter().map(ToString::to_string).collect();
    fields.run_state = Some(ApplicationRunState::new(running, BTreeSet::new(), complete));
    ApplicationContextObservation::new(fields).unwrap()
}

async fn started(
    connection: &Arc<ReadabilityContextConnection>,
    clock: &Arc<FakeRuntimeClock>,
) -> SessionApplicationContext {
    let context = SessionApplicationContext::with_intervals(
        connection.clone(),
        clock.clone(),
        1_000_000_000,
        1_000_000_000,
        SessionApplicationContext::DEFAULT_DEGRADED_CEILING_NANOSECONDS,
    );
    context.start().await.unwrap();
    context
}

fn detail(key: &str, value: &str) -> TrailErrorDetail {
    TrailErrorDetail::new(key, value)
}

/// The launch's confirmation gives up while the app is still coming up.
async fn confirmation_gives_up(context: &SessionApplicationContext, clock: &FakeRuntimeClock) {
    context.select(&ApplicationTarget::identifier(APP).unwrap()).unwrap();
    let confirming = context.clone();
    let confirmation = tokio::spawn(async move { confirming.await_foreground_polling(APP, 100, 100).await });
    clock.advance_to_sleep_until(100).await;
    assert!(!confirmation.await.unwrap().unwrap());
}

#[tokio::test]
async fn an_app_the_platform_reports_running_behind_home_is_refused_as_background_after_one_fresh_pull() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![home(&[APP], false, 1), home(&[APP], false, 2)]);
    let context = started(&connection, &clock).await;

    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Background);
    assert_eq!(connection.pull_count(), 2);

    let error = unreadable_application_error(APP, &presence).unwrap();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
    assert!(error.details.contains(&detail("presence", "background")));
    assert!(error.details.contains(&detail("applicationId", APP)));
    context.stop().await;
}

#[test]
fn a_refused_read_names_the_app_in_front_and_none_when_home_or_unknown_is_showing() {
    let error = |surface: ApplicationSurface| {
        let presence = ApplicationPresenceSnapshot {
            target_application_id: Some(APP.to_owned()),
            target_application_instance_id: None,
            presence: ApplicationPresence::Background,
            observed_surface: surface,
            origin: ApplicationPresenceOrigin::Observed,
            hint: None,
            revision: ApplicationContextRevision { generation: 1, sequence: 1 },
            observed_at_monotonic_nanoseconds: 0,
            relaunched: false,
        };
        unreadable_application_error(APP, &presence).unwrap()
    };
    assert!(
        error(ApplicationSurface::Application("com.example.other".to_owned()))
            .details
            .contains(&detail("foregroundApplicationId", "com.example.other"))
    );
    for surface in [
        ApplicationSurface::Home,
        ApplicationSurface::Unknown,
        ApplicationSurface::SystemUi { owner: Some("x".to_owned()) },
        ApplicationSurface::Application(APP.to_owned()),
    ] {
        assert!(!error(surface).details.iter().any(|detail| detail.key == "foregroundApplicationId"));
    }
}

#[tokio::test]
async fn an_app_absent_from_a_complete_run_list_is_refused_as_not_running() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![home(&[], true, 1)]);
    let context = started(&connection, &clock).await;

    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::NotRunning);
    let error = unreadable_application_error(APP, &presence).unwrap();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
    assert!(error.details.contains(&detail("presence", "not-running")));
    context.stop().await;
}

#[tokio::test]
async fn a_push_that_still_trails_a_launch_is_corrected_by_the_fresh_pull_and_the_read_goes_ahead() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![
        home(&[APP], false, 1),
        showing(ApplicationSurface::Application(APP.to_owned()), 2),
    ]);
    let context = started(&connection, &clock).await;

    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Foreground);
    assert_eq!(unreadable_application_error(APP, &presence), None);
    context.stop().await;
}

#[tokio::test]
async fn an_app_under_a_system_dialog_reads_because_the_dialog_is_what_the_agent_must_see() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut obscured = fields(ApplicationSurface::SystemUi { owner: None }, 1);
    obscured.evidence =
        Some(ApplicationContextEvidence::Obscured { application_id: APP.to_owned(), instance_id: None });
    let connection = ReadabilityContextConnection::new(vec![ApplicationContextObservation::new(obscured).unwrap()]);
    let context = started(&connection, &clock).await;

    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Obscured);
    assert_eq!(unreadable_application_error(APP, &presence), None);
    assert_eq!(connection.pull_count(), 1, "A readable presence never pulls again.");
    context.stop().await;
}

#[tokio::test]
async fn without_evidence_about_the_app_the_read_goes_ahead_because_missing_evidence_never_refuses() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![showing(
        ApplicationSurface::Application("com.example.other".to_owned()),
        1,
    )]);
    let context = started(&connection, &clock).await;

    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Unknown);
    assert_eq!(unreadable_application_error(APP, &presence), None);
    context.stop().await;
}

#[tokio::test]
async fn a_read_right_after_a_launch_that_outlasted_its_confirmation_waits_for_the_app_instead_of_refusing() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![
        home(&[APP], false, 1),
        home(&[APP], false, 2),
        home(&[APP], false, 3),
        showing(ApplicationSurface::Application(APP.to_owned()), 4),
    ]);
    let context = started(&connection, &clock).await;
    confirmation_gives_up(&context, &clock).await;

    let reading = context.clone();
    let read = tokio::spawn(async move { reading.presence_for_reading(APP).await });
    clock.advance_to_sleep_until(100 + 100_000_000).await;
    let presence = read.await.unwrap().unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Foreground);
    assert_eq!(unreadable_application_error(APP, &presence), None);
    context.stop().await;
}

#[tokio::test]
async fn once_the_launch_grace_is_over_a_read_of_an_app_still_behind_refuses_at_once() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![home(&[APP], false, 1)]);
    let context = started(&connection, &clock).await;
    confirmation_gives_up(&context, &clock).await;
    clock.advance_by(SessionApplicationContext::PENDING_FOREGROUND_GRACE_NANOSECONDS);

    // Nothing advances the clock any more: a read that waited would never return.
    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Background);
    context.stop().await;
}

#[tokio::test]
async fn ending_the_app_drops_its_pending_launch_so_the_read_refuses_without_waiting() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = ReadabilityContextConnection::new(vec![home(&[APP], false, 1)]);
    let context = started(&connection, &clock).await;
    confirmation_gives_up(&context, &clock).await;
    context.clear_selection(APP);

    // Nothing advances the clock: a read that waited would never return.
    let presence = context.presence_for_reading(APP).await.unwrap();
    assert_eq!(presence.presence, ApplicationPresence::Background);
    context.stop().await;
}

#[test]
fn only_background_and_not_running_refuse_a_read() {
    let all = [
        ApplicationPresence::Foreground,
        ApplicationPresence::Visible,
        ApplicationPresence::Obscured,
        ApplicationPresence::Background,
        ApplicationPresence::NotRunning,
        ApplicationPresence::Unknown,
    ];
    let readable: Vec<ApplicationPresence> =
        all.into_iter().filter(|presence| presence.draws_readable_screen()).collect();
    assert_eq!(
        readable,
        [
            ApplicationPresence::Foreground,
            ApplicationPresence::Visible,
            ApplicationPresence::Obscured,
            ApplicationPresence::Unknown
        ]
    );
}
