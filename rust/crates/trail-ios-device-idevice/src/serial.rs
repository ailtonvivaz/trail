//! Where blocking library calls run: off the async workers, and for some of them one at a time in the order
//! they were asked.

use std::sync::Arc;

use tokio::sync::Mutex;

/// Runs a blocking call on the blocking pool. It runs to its end even when the caller stops waiting.
pub(crate) async fn blocking<T: Send + 'static>(body: impl FnOnce() -> T + Send + 'static) -> T {
    match tokio::task::spawn_blocking(body).await {
        Ok(value) => value,
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

/// One generation's turn: input, media and close calls go through it in order.
#[derive(Clone, Default)]
pub(crate) struct SerialQueue(Arc<Mutex<()>>);

impl SerialQueue {
    pub(crate) async fn run<T: Send + 'static>(&self, body: impl FnOnce() -> T + Send + 'static) -> T {
        let turn = self.0.clone().lock_owned().await;
        // The turn travels with the call, so a caller that stops waiting does not let the next one overlap it.
        blocking(move || {
            let _turn = turn;
            body()
        })
        .await
    }
}
