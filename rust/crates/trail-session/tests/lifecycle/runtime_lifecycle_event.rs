use std::sync::{Arc, Mutex};

use trail_base::{DeviceNamespace, SharedClock, TrailError, TrailErrorCode};
use trail_device::DeviceDescriptor;
use trail_runtime::{SessionClaimKind, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration};
use trail_stream::{
    RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleTerminal, RuntimeLifecycleTerminalReason,
    RuntimeLifecycleTransition, RuntimeSessionLifecyclePhase as Phase,
};

use crate::lifecycle::helpers::{named_device, suffixed_owner};

fn session(from: Phase, to: Phase) -> RuntimeLifecycleTransition {
    RuntimeLifecycleTransition::Session { from, to }
}

fn first(events: &[RuntimeLifecycleEvent], transition: RuntimeLifecycleTransition) -> &RuntimeLifecycleEvent {
    events
        .iter()
        .find(|event| event.transition == transition)
        .unwrap_or_else(|| panic!("no {} event", transition.name()))
}

fn reason(event: &RuntimeLifecycleEvent) -> Option<RuntimeLifecycleTerminalReason> {
    event.terminal.as_ref().map(|terminal| terminal.reason)
}

#[tokio::test]
async fn session_lease_and_claim_lifecycle_emits_structured_monotonic_context() {
    let fixture = Fixture::make(100);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("primary")).await.unwrap();

    handle.with_claim(SessionClaimKind::RunnerMaintenance, |_| async { Ok(()) }).await.unwrap();
    fixture.clock.advance_by(50);
    handle.close();
    fixture.runtime.shutdown().await;

    let events = fixture.sink.snapshot();
    assert!(events.iter().all(|event| event.daemon_boot_id == "daemon-test"));
    assert!(events.iter().all(|event| event.device_id == fixture.device.device_id));
    assert!(
        events
            .windows(2)
            .all(|pair| pair[0].timestamp_monotonic_nanoseconds <= pair[1].timestamp_monotonic_nanoseconds)
    );

    let creating = first(&events, session(Phase::Vacant, Phase::Creating));
    assert_eq!(creating.correlation_id, "correlation-primary");
    assert_eq!(creating.owner.as_ref().map(|owner| owner.client_kind), Some(SessionClientKind::Test));
    assert!(creating.session_id.is_some());
    assert_eq!(creating.generation, Some(1));

    let ready = first(&events, session(Phase::Creating, Phase::Ready));
    assert_eq!(reason(ready), Some(RuntimeLifecycleTerminalReason::SetupCompleted));
    assert_eq!(ready.duration_nanoseconds, Some(0));

    let acquired = first(&events, RuntimeLifecycleTransition::LeaseAcquired);
    assert_eq!(acquired.correlation_id, "correlation-primary");
    assert!(acquired.owner.is_some());
    assert!(acquired.lease_id.is_some());
    assert_eq!(reason(acquired), Some(RuntimeLifecycleTerminalReason::LeaseAcquired));

    let claim_acquired = first(&events, RuntimeLifecycleTransition::ClaimAcquired);
    let claim_released = first(&events, RuntimeLifecycleTransition::ClaimReleased);
    assert_eq!(claim_acquired.claim.as_ref().map(|claim| claim.kind), Some(SessionClaimKind::RunnerMaintenance));
    assert_eq!(claim_released.claim, claim_acquired.claim);
    assert_eq!(claim_released.owner, claim_acquired.owner);
    assert_eq!(claim_released.lease_id, claim_acquired.lease_id);

    let released = events
        .iter()
        .find(|event| {
            event.transition == RuntimeLifecycleTransition::LeaseReleased
                && reason(event) == Some(RuntimeLifecycleTerminalReason::LeaseReleased)
        })
        .unwrap();
    assert_eq!(released.duration_nanoseconds, Some(50));
    assert_eq!(released.correlation_id, "correlation-primary");

    let closed = session(Phase::Retiring, Phase::Closed);
    assert_eq!(events.iter().filter(|event| event.transition == closed).count(), 1);
}

#[tokio::test]
async fn a_clean_setup_failure_records_codes_only_and_returns_the_slot_to_vacant() {
    let fixture = Fixture::make(500);
    let mut failure = TrailError::new(TrailErrorCode::RunnerBuildFailed, "secret-message-must-not-enter-event")
        .detail("token", "secret-token");
    failure.causes = vec![TrailErrorCode::Timeout];
    fixture.adapter.set_fault(Some(FakeStageFault::new(failure)), FakeSessionStage::Create);

    let error = fixture
        .runtime
        .open_session(&fixture.device.device_id, &owner("failure"))
        .await
        .expect_err("The injected setup failure should escape");
    assert_eq!(error.code, TrailErrorCode::RunnerBuildFailed);

    let events = fixture.sink.snapshot();
    let failed = first(&events, session(Phase::Creating, Phase::Vacant));
    assert_eq!(failed.correlation_id, "correlation-failure");
    let mut expected = RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::SetupFailed);
    expected.error_code = Some(TrailErrorCode::RunnerBuildFailed);
    expected.cause_codes = vec![TrailErrorCode::Timeout];
    expected.resource_absence_proven = Some(true);
    assert_eq!(failed.terminal, Some(expected));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn uncertain_cleanup_recovery_and_a_stale_release_remain_correlated_to_their_generation() {
    let fixture = Fixture::make(1_000);
    let old = fixture.runtime.open_session(&fixture.device.device_id, &owner("old")).await.unwrap();
    fixture.adapter.set_teardown_absence_proven(false);
    fixture.clock.advance_by(25);
    fixture.runtime.invalidate_session(
        &fixture.device.device_id,
        TrailError::new(TrailErrorCode::RunnerUnavailable, "runner failed"),
    );
    fixture.adapter.set_recovery_absence_proven(true);

    let replacement = fixture.runtime.open_session(&fixture.device.device_id, &owner("new")).await.unwrap();
    let replacement_generation = replacement.access().generation();
    old.close();
    replacement.close();
    fixture.runtime.shutdown().await;

    let events = fixture.sink.snapshot();
    let quarantined = first(&events, session(Phase::Retiring, Phase::Quarantined));
    assert_eq!(reason(quarantined), Some(RuntimeLifecycleTerminalReason::CleanupUncertain));
    assert_eq!(quarantined.terminal.as_ref().and_then(|terminal| terminal.resource_absence_proven), Some(false));

    let recovery_started = first(&events, RuntimeLifecycleTransition::QuarantineRecoveryStarted);
    let recovery_finished = first(&events, RuntimeLifecycleTransition::QuarantineRecoveryFinished);
    assert_eq!(recovery_started.correlation_id, "correlation-new");
    assert_eq!(recovery_finished.correlation_id, "correlation-new");
    assert_eq!(reason(recovery_finished), Some(RuntimeLifecycleTerminalReason::RecoveryProven));
    assert_eq!(recovery_finished.terminal.as_ref().and_then(|terminal| terminal.resource_absence_proven), Some(true));

    let stale = first(&events, RuntimeLifecycleTransition::LeaseReleaseStale);
    assert_eq!(stale.correlation_id, "correlation-old");
    assert_eq!(stale.generation, Some(old.access().generation()));
    assert_eq!(stale.terminal.as_ref().and_then(|terminal| terminal.error_code), Some(TrailErrorCode::SessionStale));
    assert!(replacement_generation > old.access().generation());
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("client", "test.operation", suffix)
}

#[derive(Default)]
struct RecordingLifecycleEventSink(Mutex<Vec<RuntimeLifecycleEvent>>);

impl RecordingLifecycleEventSink {
    fn snapshot(&self) -> Vec<RuntimeLifecycleEvent> {
        self.0.lock().unwrap().clone()
    }
}

impl RuntimeLifecycleEventSink for RecordingLifecycleEventSink {
    fn record(&self, event: RuntimeLifecycleEvent) {
        self.0.lock().unwrap().push(event);
    }
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    sink: Arc<RecordingLifecycleEventSink>,
    runtime: Arc<RuntimeCoordinator>,
}

impl Fixture {
    fn make(now: u64) -> Self {
        let device = named_device(DeviceNamespace::IosSimulator, "instrumented", "iPhone", "iOS");
        let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
        let clock = Arc::new(FakeRuntimeClock::new(now));
        let sink = Arc::new(RecordingLifecycleEventSink::default());
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-test", vec![adapter.clone()]);
        configuration.clock = clock.clone() as SharedClock;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.lifecycle_sink = sink.clone();
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        Self { device, adapter, clock, sink, runtime }
    }
}
