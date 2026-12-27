//! Passive access by generation, no lease.

use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, EventStream, SharedClock, TrailError, TrailErrorCode};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    RuntimeShutdownPreparingConnection, SessionClientKind, SessionLifecycleState, SessionOwnerRequest,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use trail_session::{
    PassiveSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionGenerationEvent,
};

use crate::devices::support::owner;

/// What the fake's plain connection offers; a passive read asks the connection for a capability.
type Connection = dyn RuntimeShutdownPreparingConnection;

struct Fixture {
    device_id: DeviceId,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture() -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "passive-access").unwrap();
    let mut init =
        DeviceDescriptorInit::new(device_id.clone(), "Device passive-access", "Fake", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-passive-access".to_owned());
    let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(init).unwrap()]));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-passive-access", vec![adapter.clone()]);
    configuration.policy = RuntimePolicy { idle_retention_nanoseconds: 10, ..RuntimePolicy::DEFAULT };
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    Fixture { device_id, adapter, clock, runtime }
}

fn passive_owner(suffix: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("passive-{suffix}"), "passive.test", &format!("correlation-{suffix}"))
}

async fn ready(events: &mut EventStream<SessionGenerationEvent>) -> PassiveSessionAccess {
    match events.next().await {
        Some(SessionGenerationEvent::Ready(access)) => access,
        other => panic!("Expected a ready generation, got {other:?}"),
    }
}

#[tokio::test]
async fn subscribing_creates_no_session_ready_on_open_snapshot_for_a_late_subscriber() {
    let fixture = fixture();
    let device_id = fixture.device_id.clone();

    let mut early = fixture.runtime.session_generations(&device_id);
    assert_eq!(fixture.adapter.create_count(), 0);

    let handle = fixture.runtime.open_session(&device_id, &passive_owner("open")).await.unwrap();
    let access = ready(&mut early).await;
    assert_eq!(access.generation(), handle.access().generation());
    assert_eq!(access.session_id(), handle.access().session_id());
    assert_eq!(access.device_id(), &device_id);

    // A subscriber that arrives later gets the live generation first.
    let mut late = fixture.runtime.session_generations(&device_id);
    let snapshot = ready(&mut late).await;
    assert_eq!(snapshot.session_id(), handle.access().session_id());
    assert_eq!(fixture.adapter.create_count(), 1);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn retirement_emits_ending_and_fences_the_access_with_session_stale() {
    let fixture = fixture();
    let device_id = fixture.device_id.clone();
    let mut events = fixture.runtime.session_generations(&device_id);

    let handle = fixture.runtime.open_session(&device_id, &passive_owner("end")).await.unwrap();
    let access = ready(&mut events).await;
    // Reads through the generation work while it lives.
    let value = access.with_platform_connection(|_: Arc<Connection>| async { Ok(7) }).await.unwrap();
    assert_eq!(value, 7);

    handle.close();
    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();

    let Some(SessionGenerationEvent::Ending { session_id, generation }) = events.next().await else {
        panic!("Expected the generation to end");
    };
    assert_eq!(session_id, access.session_id());
    assert_eq!(generation, access.generation());

    let error = access.with_platform_connection(|_: Arc<Connection>| async { Ok(0) }).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_passive_access_does_not_keep_the_session_from_retiring_when_idle() {
    let fixture = fixture();
    let device_id = fixture.device_id.clone();
    let mut events = fixture.runtime.session_generations(&device_id);

    let handle = fixture.runtime.open_session(&device_id, &passive_owner("idle")).await.unwrap();
    let access = ready(&mut events).await;
    handle.close();
    // A passive read right before the sweep must not count as activity.
    access.with_platform_connection(|_: Arc<Connection>| async { Ok(()) }).await.unwrap();
    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();

    let ending = events.next().await;
    assert!(matches!(ending, Some(SessionGenerationEvent::Ending { .. })), "{ending:?}");
    // Retirement tears the connection down in the background.
    let mut remaining = fixture.adapter.active_session_count();
    for _ in 0..1_000 {
        if remaining == 0 {
            break;
        }
        tokio::task::yield_now().await;
        remaining = fixture.adapter.active_session_count();
    }
    assert_eq!(remaining, 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failure_through_the_passive_access_never_retires_the_generation() {
    let fixture = fixture();
    let device_id = fixture.device_id.clone();
    let mut events = fixture.runtime.session_generations(&device_id);

    let handle = fixture.runtime.open_session(&device_id, &passive_owner("fail")).await.unwrap();
    let access = ready(&mut events).await;
    // Codes that retire a generation when a lease holder hits them, unmarked.
    for code in [TrailErrorCode::Timeout, TrailErrorCode::RunnerUnavailable, TrailErrorCode::DeviceNotReady] {
        let error = access
            .with_platform_connection(move |_: Arc<Connection>| async move {
                Err::<i32, _>(TrailError::new(code, "Injected passive failure."))
            })
            .await
            .unwrap_err();
        assert_eq!(error.code, code);
    }

    // Same generation, still ready, still usable by its owner.
    handle.access().ping().await.unwrap();
    let snapshot =
        fixture.runtime.session_snapshots().into_iter().find(|snapshot| snapshot.device_id == device_id).unwrap();
    assert_eq!(snapshot.state, SessionLifecycleState::Ready);
    assert_eq!(snapshot.generation, handle.access().generation());
    assert_eq!(snapshot.passive_companions, 1);
    assert_eq!(fixture.adapter.create_count(), 1);
    handle.close();
    fixture.runtime.shutdown().await;
}
