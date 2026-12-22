//! A live feed from a provider: its events and how to close it.

use futures_util::future::BoxFuture;
use std::future::Future;
use std::sync::Arc;
use trail_base::{EventStream, TrailResult};

type CloseOperation = Arc<dyn Fn() -> BoxFuture<'static, ()> + Send + Sync>;

/// `events` ends when the producer does; an `Err` is its failure. Closing is idempotent at the
/// provider boundary.
pub struct Subscription<T> {
    pub events: EventStream<TrailResult<T>>,
    close: CloseOperation,
}

impl<T> Subscription<T> {
    pub fn new<F>(events: EventStream<TrailResult<T>>, close: impl Fn() -> F + Send + Sync + 'static) -> Self
    where
        F: Future<Output = ()> + Send + 'static,
    {
        Self { events, close: Arc::new(move || Box::pin(close())) }
    }

    pub async fn close(&self) {
        (self.close)().await;
    }

    pub(crate) fn into_parts(self) -> (EventStream<TrailResult<T>>, CloseOperation) {
        (self.events, self.close)
    }
}
