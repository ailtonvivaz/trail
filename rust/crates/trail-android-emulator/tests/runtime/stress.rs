use std::collections::HashSet;
use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_session::SessionHandle;
use trail_session::testing::{FakeSessionStage, FakeStageBarrier};

use crate::fixture::AndroidHardeningFixture;

async fn acquire(fixture: &AndroidHardeningFixture, name: &str) -> TrailResult<SessionHandle> {
    fixture.runtime.open_session(&fixture.device.device_id, &AndroidHardeningFixture::owner(name)).await
}

/// One hundred shared-generation cycles leave no owner or resource behind.
#[tokio::test]
async fn one_hundred_shared_generation_cycles() {
    let fixture = AndroidHardeningFixture::new();
    let cycle_count = 100;

    for index in 0..cycle_count {
        // Both opens run to completion before either is judged, so a failure in one cannot orphan
        // the handle the other acquired.
        let (first_name, second_name) = (format!("cycle-{index}-a"), format!("cycle-{index}-b"));
        let (first, second) = tokio::join!(acquire(&fixture, &first_name), acquire(&fixture, &second_name));
        let (first, second) = match (first, second) {
            (Ok(first), Ok(second)) => (first, second),
            (first, second) => {
                for handle in [first.as_ref().ok(), second.as_ref().ok()].into_iter().flatten() {
                    handle.close();
                }
                panic!("cycle {index} failed to open: {:?} {:?}", first.err(), second.err());
            }
        };

        assert_eq!(first.access().session_id(), second.access().session_id());
        assert_eq!(first.access().generation(), index + 1);
        assert_eq!(second.access().generation(), index + 1);
        let held = fixture.runtime.session_snapshots().first().cloned().expect("the held Session's snapshot");
        assert_eq!(held.refcount, 2);
        assert_eq!(held.owners.len(), 2);

        first.close();
        second.close();

        let idle = fixture.runtime.session_snapshots().first().cloned().expect("the idle Session's snapshot");
        assert_eq!(idle.refcount, 0);
        assert!(idle.owners.is_empty());
        assert!(idle.claims.is_empty());
        fixture.runtime.invalidate_session(
            &fixture.device.device_id,
            TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The deterministic Android stress cycle retired its generation.",
            ),
        );
    }

    let report = fixture.runtime.shutdown().await;
    let events = fixture.adapter.recorded_events();
    let ledger = fixture.adapter.resource_ledger();
    let count = |stage: FakeSessionStage| events.iter().filter(|event| event.stage == stage).count();

    assert_eq!(count(FakeSessionStage::Resolve), cycle_count as usize);
    assert_eq!(count(FakeSessionStage::Create), cycle_count as usize);
    assert_eq!(count(FakeSessionStage::Shutdown), cycle_count as usize);
    assert_eq!(count(FakeSessionStage::AdapterShutdown), 1);
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert_eq!(fixture.adapter.active_setup_resource_count(None), 0);
    assert!(ledger.is_empty());
}

/// A cancellation burst reconciles every owner behind one bounded connection.
#[tokio::test]
async fn cancellation_burst_is_reconciled() {
    let fixture = Arc::new(AndroidHardeningFixture::new());
    let acquisition_count = 32;
    let cancelled_count = acquisition_count / 2;
    let start = Arc::new(FakeStageBarrier::new(false));
    let creation = fixture.adapter.barrier(FakeSessionStage::Create);
    creation.close();

    let acquisitions: Vec<_> = (0..acquisition_count)
        .map(|index| {
            let (fixture, start) = (fixture.clone(), start.clone());
            tokio::spawn(async move {
                start.arrive_and_wait().await;
                acquire(&fixture, &format!("burst-{index}")).await
            })
        })
        .collect();

    start.wait_for_arrivals(acquisition_count).await;
    start.open();
    creation.wait_for_arrivals(1).await;
    // Every acquisition reaches the Runtime and waits on the one creation before half of them
    // are dropped there.
    for _ in 0..100 {
        tokio::task::yield_now().await;
    }
    for task in &acquisitions[..cancelled_count] {
        task.abort();
    }
    creation.open();

    let mut opened = Vec::new();
    let mut cancelled = 0;
    let mut failures = Vec::new();
    for task in acquisitions {
        match task.await {
            Ok(Ok(handle)) => opened.push(handle),
            Ok(Err(error)) => failures.push(error.code),
            Err(error) if error.is_cancelled() => cancelled += 1,
            Err(error) => panic!("an acquisition panicked: {error}"),
        }
    }

    assert_eq!(cancelled, cancelled_count);
    assert_eq!(opened.len(), acquisition_count - cancelled_count);
    assert!(failures.is_empty(), "{failures:?}");
    assert_eq!(fixture.adapter.create_count(), 1);
    assert_eq!(fixture.adapter.active_session_count(), 1);
    let held = fixture.runtime.session_snapshots().first().cloned().expect("the held Session's snapshot");
    assert_eq!(held.refcount, opened.len());
    assert_eq!(held.owners.len(), opened.len());
    let session_ids: HashSet<&str> = opened.iter().map(|handle| handle.access().session_id()).collect();
    assert_eq!(session_ids.len(), 1);
    let generations: HashSet<u64> = opened.iter().map(|handle| handle.access().generation()).collect();
    assert_eq!(generations, HashSet::from([1]));

    for handle in &opened {
        handle.close();
    }
    let idle = fixture.runtime.session_snapshots().first().cloned().expect("the idle Session's snapshot");
    assert_eq!(idle.refcount, 0);
    assert!(idle.owners.is_empty());

    let report = fixture.runtime.shutdown().await;
    let ledger = fixture.adapter.resource_ledger();
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert_eq!(fixture.adapter.active_setup_resource_count(None), 0);
    assert!(ledger.is_empty());
}
