//! The single observation permit of a Session generation.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use trail_android::AndroidSynchronizationObservationGate;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

#[derive(Default)]
struct ProbeState {
    started: Vec<String>,
    active: usize,
    maximum_concurrent: usize,
    releases: HashMap<String, oneshot::Sender<()>>,
}

/// Observations that run until the test releases them.
#[derive(Clone, Default)]
struct Probe(Arc<Mutex<ProbeState>>);

impl Probe {
    fn run(&self, identifier: &'static str) -> impl Future<Output = TrailResult<String>> + Send + 'static {
        let probe = self.clone();
        async move {
            let (release, released) = oneshot::channel();
            {
                let mut state = probe.0.lock().unwrap();
                state.active += 1;
                state.maximum_concurrent = state.maximum_concurrent.max(state.active);
                state.started.push(identifier.to_owned());
                state.releases.insert(identifier.to_owned(), release);
            }
            released.await.unwrap();
            probe.0.lock().unwrap().active -= 1;
            Ok(identifier.to_owned())
        }
    }

    fn observe(
        &self,
        gate: &AndroidSynchronizationObservationGate,
        identifier: &'static str,
    ) -> JoinHandle<TrailResult<String>> {
        let gate = gate.clone();
        let operation = self.run(identifier);
        tokio::spawn(async move { gate.with_observation(operation).await })
    }

    fn started(&self) -> Vec<String> {
        self.0.lock().unwrap().started.clone()
    }

    fn maximum_concurrent(&self) -> usize {
        self.0.lock().unwrap().maximum_concurrent
    }

    fn release(&self, identifier: &str) {
        let release = self.0.lock().unwrap().releases.remove(identifier).unwrap();
        release.send(()).unwrap();
    }

    async fn wait_until_started(&self, identifier: &str) {
        wait_until(|| self.started().iter().any(|started| started == identifier)).await;
    }
}

async fn wait_until(mut condition: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while !condition() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}

async fn wait_for_queued_count(count: usize, gate: &AndroidSynchronizationObservationGate) {
    wait_until(|| gate.snapshot().queued_observation_count == count).await;
}

#[tokio::test]
async fn semantic_and_visual_observations_share_one_fifo_lane() {
    let gate = AndroidSynchronizationObservationGate::with_capacity(3);
    let probe = Probe::default();

    let semantic = probe.observe(&gate, "semantic");
    probe.wait_until_started("semantic").await;
    let visual = probe.observe(&gate, "visual");
    wait_for_queued_count(1, &gate).await;
    let next_semantic = probe.observe(&gate, "semantic-next");
    wait_for_queued_count(2, &gate).await;

    assert_eq!(probe.started(), ["semantic"]);
    assert_eq!(probe.maximum_concurrent(), 1);

    probe.release("semantic");
    assert_eq!(semantic.await.unwrap().unwrap(), "semantic");
    probe.wait_until_started("visual").await;
    assert_eq!(probe.started(), ["semantic", "visual"]);

    probe.release("visual");
    assert_eq!(visual.await.unwrap().unwrap(), "visual");
    probe.wait_until_started("semantic-next").await;
    probe.release("semantic-next");
    assert_eq!(next_semantic.await.unwrap().unwrap(), "semantic-next");

    assert_eq!(probe.started(), ["semantic", "visual", "semantic-next"]);
    assert_eq!(probe.maximum_concurrent(), 1);
    let snapshot = gate.snapshot();
    assert!(!snapshot.observation_in_flight);
    assert_eq!(snapshot.queued_observation_count, 0);
    assert!(!snapshot.is_invalidated);
}

#[tokio::test]
async fn a_cancelled_waiter_is_removed_without_releasing_the_active_observation() {
    let gate = AndroidSynchronizationObservationGate::with_capacity(2);
    let probe = Probe::default();
    let active = probe.observe(&gate, "active");
    probe.wait_until_started("active").await;
    let cancelled = probe.observe(&gate, "cancelled");
    wait_for_queued_count(1, &gate).await;

    cancelled.abort();
    assert!(cancelled.await.unwrap_err().is_cancelled());

    assert!(gate.snapshot().observation_in_flight);
    assert_eq!(gate.snapshot().queued_observation_count, 0);
    assert_eq!(probe.started(), ["active"]);
    probe.release("active");
    assert_eq!(active.await.unwrap().unwrap(), "active");
}

#[tokio::test]
async fn cancelling_an_active_capture_does_not_release_its_permit_before_it_returns() {
    let gate = AndroidSynchronizationObservationGate::with_capacity(1);
    let probe = Probe::default();
    let active = probe.observe(&gate, "active");
    probe.wait_until_started("active").await;
    let queued = probe.observe(&gate, "queued");
    wait_for_queued_count(1, &gate).await;

    active.abort();
    assert!(active.await.unwrap_err().is_cancelled());
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(probe.started(), ["active"]);
    assert!(gate.snapshot().observation_in_flight);

    probe.release("active");
    probe.wait_until_started("queued").await;
    probe.release("queued");
    assert_eq!(queued.await.unwrap().unwrap(), "queued");
    assert_eq!(probe.maximum_concurrent(), 1);
}

#[tokio::test]
async fn the_bounded_queue_rejects_excess_observations_before_their_operation_starts() {
    let gate = AndroidSynchronizationObservationGate::with_capacity(1);
    let probe = Probe::default();
    let active = probe.observe(&gate, "active");
    probe.wait_until_started("active").await;
    let queued = probe.observe(&gate, "queued");
    wait_for_queued_count(1, &gate).await;

    let error = gate.with_observation(probe.run("excess")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("android_synchronization_queue_full"));
    assert_eq!(probe.started(), ["active"]);
    probe.release("active");
    assert_eq!(active.await.unwrap().unwrap(), "active");
    probe.wait_until_started("queued").await;
    probe.release("queued");
    assert_eq!(queued.await.unwrap().unwrap(), "queued");
}

#[tokio::test]
async fn a_failed_observation_releases_its_permit_for_the_next_capture() {
    let gate = AndroidSynchronizationObservationGate::new();
    let failure =
        TrailError::new(TrailErrorCode::ApplicationNotForeground, "The observed application is not foreground.");
    let thrown = failure.clone();

    let error = gate.with_observation(async move { Err::<String, _>(thrown) }).await.unwrap_err();

    assert_eq!(error, failure);
    assert_eq!(gate.with_observation(async { Ok("next") }).await.unwrap(), "next");
    assert!(!gate.snapshot().observation_in_flight);
}

#[tokio::test]
async fn close_fences_queued_and_new_observations_while_the_active_capture_drains() {
    let gate = AndroidSynchronizationObservationGate::with_capacity(2);
    let probe = Probe::default();
    let active = probe.observe(&gate, "active");
    probe.wait_until_started("active").await;
    let queued = probe.observe(&gate, "queued");
    wait_for_queued_count(1, &gate).await;

    gate.close();

    let error = queued.await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Cancelled);
    assert_eq!(error.detail_value("reason"), Some("android_synchronization_closed"));
    let refused = gate.with_observation(async { Ok("new") }).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::Cancelled);
    assert_eq!(probe.started(), ["active"]);
    assert!(gate.snapshot().observation_in_flight);
    assert!(gate.snapshot().is_invalidated);
    probe.release("active");
    assert_eq!(active.await.unwrap().unwrap(), "active");
    assert!(!gate.snapshot().observation_in_flight);
}

#[tokio::test]
async fn the_first_structural_invalidation_remains_the_terminal_error() {
    let gate = AndroidSynchronizationObservationGate::new();
    let structural = TrailError::new(TrailErrorCode::ProtocolMismatch, "Malformed Android observation.");

    gate.invalidate(structural.clone());
    gate.close();

    let error = gate.with_observation(async { Ok("unreachable") }).await.unwrap_err();
    assert_eq!(error, structural);
}
