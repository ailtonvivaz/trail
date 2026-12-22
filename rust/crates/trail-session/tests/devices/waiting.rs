//! Waiting for background tasks without real time: the tests run on one thread, so yielding lets
//! every ready task run.

/// Lets the tasks that are ready run until they park.
pub async fn settle() {
    for _ in 0..1_000 {
        tokio::task::yield_now().await;
    }
}

/// Yields until `condition` holds.
pub async fn eventually(mut condition: impl AsyncFnMut() -> bool) {
    // A bound against a hang: it returns as soon as the condition holds.
    for _ in 0..100_000 {
        if condition().await {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("Condition never held");
}
