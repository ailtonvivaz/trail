use std::sync::Arc;

use trail_base::{DeviceNamespace, SharedClock, TrailError, TrailErrorCode};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration};

use crate::lifecycle::helpers::named_device;
use crate::lifecycle::support::owner;

#[tokio::test]
async fn one_thousand_create_acquire_release_and_invalidate_cycles_leave_no_owned_resources() {
    let cycle_count = 1_000_u64;
    let device = named_device(DeviceNamespace::IosSimulator, "resource-stress", "Resource Stress Device", "Fake");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut configuration = RuntimeCoordinatorConfiguration::new("resource-stress", vec![adapter.clone()]);
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();

    for index in 0..cycle_count {
        let name = format!("resource-stress-{index}");
        let request = owner(trail_runtime::SessionClientKind::Test, &name, "stress.lifecycle", &name);
        let handle = runtime.open_session(&device.device_id, &request).await.unwrap();
        assert_eq!(handle.access().generation(), index + 1);
        handle.access().ping().await.unwrap();

        let acquired_snapshots = runtime.session_snapshots();
        assert_eq!(acquired_snapshots.len(), 1);
        assert_eq!(acquired_snapshots.first().map(|snapshot| snapshot.refcount), Some(1));
        assert_eq!(acquired_snapshots.first().map(|snapshot| snapshot.owners.len()), Some(1));

        handle.close();
        let released_snapshots = runtime.session_snapshots();
        assert_eq!(released_snapshots.len(), 1);
        assert_eq!(released_snapshots.first().map(|snapshot| snapshot.refcount), Some(0));
        assert_eq!(released_snapshots.first().map(|snapshot| snapshot.owners.is_empty()), Some(true));

        runtime.invalidate_session(
            &device.device_id,
            TrailError::new(TrailErrorCode::DeviceChanged, "The deterministic stress cycle invalidated the Session."),
        );
    }

    let shutdown_report = runtime.shutdown().await;
    let final_snapshots = runtime.session_snapshots();
    let final_owner_count: usize = final_snapshots.iter().map(|snapshot| snapshot.owners.len()).sum();
    let ledger = adapter.resource_ledger();
    let events = adapter.recorded_events();
    let count = |stage| events.iter().filter(|event| event.stage == stage).count() as u64;

    assert_eq!(count(FakeSessionStage::Resolve), cycle_count);
    assert_eq!(count(FakeSessionStage::Create), cycle_count);
    assert_eq!(count(FakeSessionStage::Ping), cycle_count * 2);
    assert_eq!(count(FakeSessionStage::Shutdown), cycle_count);
    assert_eq!(count(FakeSessionStage::Recover), 0);
    assert_eq!(count(FakeSessionStage::AdapterShutdown), 1);
    assert!(final_snapshots.is_empty());
    assert_eq!(final_owner_count, 0);
    assert!(shutdown_report.cleanup_failures.is_empty());
    assert_eq!(ledger.active_connections, 0);
    assert_eq!(adapter.active_setup_resource_count(None), 0);
    assert_eq!(ledger.pending_barrier_continuations, 0);
    assert_eq!(ledger.pending_barrier_observers, 0);
    assert_eq!(clock.pending_sleeps(), 0);
    assert_eq!(ledger.owned_tasks, 0);
    assert_eq!(ledger.owned_timers, 0);
    assert_eq!(ledger.owned_child_processes, 0);
    assert_eq!(ledger.owned_file_descriptors, 0);
    assert!(ledger.is_empty());
}
