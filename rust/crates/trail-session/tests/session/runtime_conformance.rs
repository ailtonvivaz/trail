use std::sync::Arc;

use trail_session::testing::{FakeSessionAdapter, RuntimeConformanceHarness};

use crate::session::support::{device_id, runtime_with, started_device};

#[tokio::test]
async fn the_fake_passes_the_adapter_neutral_shared_lifecycle() {
    let device_id = device_id("conformance");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![started_device(&device_id, "boot-conformance")]));
    let harness = runtime_with(vec![adapter.clone()], 0).unwrap();

    let result = RuntimeConformanceHarness::exercise_shared_lifecycle(&harness.runtime, &device_id).await.unwrap();
    assert_eq!(result.first_session_id, result.second_session_id);
    assert_eq!(result.generation, 1);
    assert_eq!(result.final_snapshots.first().map(|snapshot| snapshot.refcount), Some(0));
    assert_eq!(adapter.create_count(), 1);
    harness.runtime.shutdown().await;
}
